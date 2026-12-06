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
  people: [{ id: `u_${taskId}`, name: `Host of ${title}`, avatar: null }],
  hosted: false,
  activeAt: 1,
});

const colleague = (id: string, name: string) => ({
  id,
  name,
  email: `${id}@example.com`,
  avatar: null,
});

function mount(
  calls: (name: string, params: unknown) => unknown,
  kind: "team" | "personal" = "team",
  // Opened from the person's own Workspace, with Acme's Tasks to send into.
  fromOwn = false
) {
  const onClose = vi.fn();
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "workspaces"
        ? {
            status: "ready",
            activeWorkspaceId: fromOwn ? "ws_me" : "ws_acme",
            workspaces: [
              ...(fromOwn
                ? [{ id: "ws_me", groupId: "g_me", name: "Me", kind: "personal" }]
                : []),
              {
                id: "ws_acme",
                groupId: "g_acme",
                name: "Acme",
                kind,
                orgName: "Acme",
              },
            ],
          }
        : topic.topic === "taskRequests" && topic.prefer === "ws_acme"
          ? {
              workspace: "ws_acme",
              people: [colleague("u_lin", "Lin Chen"), colleague("u_zhao", "Zhao Yi")],
              grants: [],
              targets: [],
              incoming: [],
              sent: [],
              links: [],
              own: "review",
              error: false,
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

function mountDualTeams(calls: (name: string, params: unknown) => unknown) {
  const onClose = vi.fn();
  const fromPersonal: ForwardSource = {
    ...source,
    workspaceId: "ws_me",
    groupId: "g_me",
  };
  const core = createScriptedCore({
    values: (topic) => {
      if (topic.topic === "workspaces") {
        return {
          status: "ready",
          activeWorkspaceId: "ws_me",
          workspaces: [
            { id: "ws_me", groupId: "g_me", name: "Me", kind: "personal" },
            {
              id: "ws_acme",
              groupId: "g_acme",
              name: "Acme",
              kind: "team",
              orgName: "Acme",
            },
            {
              id: "ws_northwind",
              groupId: "g_northwind",
              name: "Northwind",
              kind: "team",
              orgName: "Northwind",
            },
          ],
        };
      }
      if (topic.topic === "taskRequests" && topic.prefer === "ws_acme") {
        return {
          workspace: "ws_acme",
          people: [colleague("u_lin", "Lin Chen")],
          grants: [],
          targets: [],
          incoming: [],
          sent: [],
          links: [],
          own: "review",
          error: false,
        };
      }
      if (topic.topic === "taskRequests" && topic.prefer === "ws_northwind") {
        return {
          workspace: "ws_northwind",
          people: [colleague("u_mei", "Mei Zhou")],
          grants: [],
          targets: [],
          incoming: [],
          sent: [],
          links: [],
          own: "review",
          error: false,
        };
      }
      return undefined;
    },
    calls,
  });
  const root = createRootRoute({
    component: () =>
      core.wrap(
        <>
          <ForwardToCollaborationDialog onClose={onClose} source={fromPersonal} />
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
  it("sends the message to the Task picked, without its files when unticked", async () => {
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
    await user().click(screen.getByRole("button", { name: /Send/ }));
    await flush();

    expect(core.sentTo("collaborations.forward")).toEqual([
      {
        group: "g_t_hiring",
        task: "t_hiring",
        sourceGroup: "g_acme",
        sourceConversation: "cnv_home",
        sourceMessage: "msg_1",
        attachments: [],
        key: expect.stringMatching(/^fwd_.+:t_hiring$/),
      },
    ]);
    expect(onClose).toHaveBeenCalled();
    expect(screen.getByTestId("collab-forward-sent").textContent).toContain(
      "Sent to Hiring"
    );
  });

  it("with no Team Workspace to send into, says how to start one and cannot send", async () => {
    mount(
      (name) => (name === "collaborations.forwardTargets" ? { targets: [] } : null),
      "personal"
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

  it("starts a new Task together with the teammates picked, then sends the message with its files into it", async () => {
    const { core, onClose } = mount((name) => {
      if (name === "collaborations.forwardTargets") return { targets: [] };
      if (name === "collaborations.start")
        return { task: { id: "t_new", group_id: "g_new" } };
      return null;
    });
    await flush();
    // Nothing to send to yet: a new one is picked, and needs someone to start with.
    expect(screen.getByRole("radio", { name: /New collaboration/ })).toHaveProperty(
      "checked",
      true
    );
    expect(screen.queryByTestId("collab-forward-new-workspace")).toBeNull();
    const send = screen.getByRole("button", { name: /Send/ });
    expect(send).toHaveProperty("disabled", true);

    await user().click(screen.getByTestId("people-together-with"));
    await user().click(
      await screen.findByRole("menuitemcheckbox", { name: "Lin Chen" })
    );
    await user().keyboard("{Escape}");
    await user().click(screen.getByRole("button", { name: /Send/ }));
    await flush();

    expect(core.sentTo("collaborations.start")).toEqual([
      {
        workspace: "ws_acme",
        people: ["u_lin"],
        content: "Sharing a message with the team:",
        title: "The launch checklist is ready.",
        key: expect.stringMatching(/^fwd_[A-Za-z0-9_-]+_new$/),
      },
    ]);
    // A line that leads to it went first; the message follows with its files, as any send.
    expect(core.sentTo("collaborations.forward")).toEqual([
      {
        group: "g_new",
        task: "t_new",
        sourceGroup: "g_acme",
        sourceConversation: "cnv_home",
        sourceMessage: "msg_1",
        key: expect.stringMatching(/^fwd_.+:t_new$/),
      },
    ]);
    expect(onClose).toHaveBeenCalled();
    expect(screen.getByTestId("collab-forward-sent").textContent).toContain(
      "Started The launch checklist is ready."
    );
  });

  it("a new Task without the files starts with the message's words alone", async () => {
    const { core } = mount((name) => {
      if (name === "collaborations.forwardTargets")
        return { targets: [target("t_launch", "Launch week", 4)] };
      if (name === "collaborations.start")
        return { task: { id: "t_new", group_id: "g_new" } };
      return null;
    });
    await flush();
    await user().click(screen.getByRole("radio", { name: /New collaboration/ }));
    await user().click(screen.getByTestId("people-together-with"));
    await user().click(
      await screen.findByRole("menuitemcheckbox", { name: "Zhao Yi" })
    );
    await user().keyboard("{Escape}");
    await user().click(
      screen.getByRole("checkbox", { name: /Include 2 attached files/ })
    );
    await user().click(screen.getByRole("button", { name: /Send/ }));
    await flush();
    expect(core.sentTo("collaborations.start")).toEqual([
      expect.objectContaining({
        people: ["u_zhao"],
        content: "The launch checklist is ready.",
      }),
    ]);
    expect(core.sentTo("collaborations.forward")).toEqual([]);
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

  it("a new Task started whose send failed takes the message when asked again, without its files", async () => {
    let forwards = 0;
    const { core, onClose } = mount((name) => {
      if (name === "collaborations.forwardTargets") return { targets: [] };
      if (name === "collaborations.start")
        return { task: { id: "t_new", group_id: "g_new" } };
      if (name === "collaborations.forward" && forwards++ === 0)
        throw Object.assign(new Error("too large"), {
          code: "file_too_large",
          status: 413,
        });
      return null;
    });
    await flush();
    await user().click(screen.getByTestId("people-together-with"));
    await user().click(
      await screen.findByRole("menuitemcheckbox", { name: "Lin Chen" })
    );
    await user().keyboard("{Escape}");
    await user().click(screen.getByRole("button", { name: /Send/ }));
    await flush();
    expect(onClose).not.toHaveBeenCalled();

    await user().click(
      screen.getByRole("checkbox", { name: /Include 2 attached files/ })
    );
    await user().click(screen.getByRole("button", { name: /Send/ }));
    await flush();
    // The Task is not started twice; the message goes into the one started, now without its files.
    expect(core.sentTo("collaborations.start")).toHaveLength(1);
    expect(core.sentTo("collaborations.forward")).toEqual([
      expect.objectContaining({ task: "t_new" }),
      expect.objectContaining({ task: "t_new", attachments: [] }),
    ]);
    expect(onClose).toHaveBeenCalled();
  });

  it("opened from the person's own Workspace, a Task's people are named from its own Workspace", async () => {
    mount(
      (name) =>
        name === "collaborations.forwardTargets"
          ? {
              targets: [
                {
                  ...target("t_launch", "Launch week", 2),
                  hosted: true,
                  people: [{ id: "u_lin", name: null, avatar: null }],
                },
              ],
            }
          : null,
      "team",
      true
    );
    await flush();
    expect(
      screen.getByRole("radio", { name: /Launch week/ }).closest("label")?.textContent
    ).toContain("LC");
  });

  it("drops a selected colleague who becomes blocked while the dialog is open before submitting", async () => {
    const { core, onClose } = mount((name) => {
      if (name === "collaborations.forwardTargets") return { targets: [] };
      if (name === "collaborations.start")
        return { task: { id: "t_unblocked", group_id: "g_unblocked" } };
      return null;
    });
    await flush();

    // Select both colleagues while both are unblocked.
    await user().click(screen.getByTestId("people-together-with"));
    await user().click(
      await screen.findByRole("menuitemcheckbox", { name: "Lin Chen" })
    );
    await user().click(
      await screen.findByRole("menuitemcheckbox", { name: "Zhao Yi" })
    );
    await user().keyboard("{Escape}");

    // While the dialog stays open, Zhao Yi gets blocked.
    core.emit("taskRequests", {
      workspace: "ws_acme",
      people: [
        colleague("u_lin", "Lin Chen"),
        { ...colleague("u_zhao", "Zhao Yi"), blocked: true },
      ],
      grants: [],
      targets: [],
      incoming: [],
      sent: [],
      links: [],
      own: "review",
      error: false,
    });
    await flush();

    // Submitting sends only the remaining unblocked colleague (matching the visible selection).
    await user().click(screen.getByRole("button", { name: /Send/ }));
    await flush();

    expect(core.sentTo("collaborations.start")).toEqual([
      expect.objectContaining({
        workspace: "ws_acme",
        people: ["u_lin"],
      }),
    ]);
    expect(onClose).toHaveBeenCalled();
  });

  it("does not retry forwarding into the old started task when a selected colleague is blocked after a failed forward", async () => {
    let starts = 0;
    let forwards = 0;
    const { core, onClose } = mount((name) => {
      if (name === "collaborations.forwardTargets") return { targets: [] };
      if (name === "collaborations.start") {
        starts += 1;
        return {
          task: {
            id: starts === 1 ? "t_old" : "t_fresh",
            group_id: starts === 1 ? "g_old" : "g_fresh",
          },
        };
      }
      if (name === "collaborations.forward") {
        forwards += 1;
        if (forwards === 1)
          throw Object.assign(new Error("too large"), {
            code: "file_too_large",
            status: 413,
          });
        return { message: { id: "m_ok" } };
      }
      return null;
    });
    await flush();

    // Select both colleagues and send with files: start succeeds (t_old), forward fails.
    await user().click(screen.getByTestId("people-together-with"));
    await user().click(
      await screen.findByRole("menuitemcheckbox", { name: "Lin Chen" })
    );
    await user().click(
      await screen.findByRole("menuitemcheckbox", { name: "Zhao Yi" })
    );
    await user().keyboard("{Escape}");
    await user().click(screen.getByRole("button", { name: /Send/ }));
    await flush();

    expect(core.sentTo("collaborations.start")).toHaveLength(1);
    expect(core.sentTo("collaborations.forward")).toEqual([
      expect.objectContaining({ task: "t_old" }),
    ]);
    expect(onClose).not.toHaveBeenCalled();

    // Zhao Yi becomes blocked while the dialog remains open for retry.
    core.emit("taskRequests", {
      workspace: "ws_acme",
      people: [
        colleague("u_lin", "Lin Chen"),
        { ...colleague("u_zhao", "Zhao Yi"), blocked: true },
      ],
      grants: [],
      targets: [],
      incoming: [],
      sent: [],
      links: [],
      own: "review",
      error: false,
    });
    await flush();

    // Retrying must NOT forward a second time to t_old (which still contains blocked Zhao Yi);
    // it starts a fresh task for only Lin Chen (with a new idempotency key) and forwards there.
    await user().click(screen.getByRole("button", { name: /Send/ }));
    await flush();

    const startCalls = core.sentTo("collaborations.start") as Array<{
      workspace: string;
      people: string[];
      key: string;
    }>;
    expect(startCalls).toEqual([
      expect.objectContaining({ workspace: "ws_acme", people: ["u_lin", "u_zhao"] }),
      expect.objectContaining({ workspace: "ws_acme", people: ["u_lin"] }),
    ]);
    expect(startCalls[1]?.key).not.toBe(startCalls[0]?.key);
    expect(core.sentTo("collaborations.forward")).toEqual([
      expect.objectContaining({ task: "t_old" }),
      expect.objectContaining({ task: "t_fresh" }),
    ]);
    expect(onClose).toHaveBeenCalled();
  });

  it("collapses multiple Team Workspaces into one New collaboration option with a workspace dropdown", async () => {
    const { core, onClose } = mountDualTeams((name) => {
      if (name === "collaborations.forwardTargets")
        return { targets: [target("t_launch", "Launch week", 4)] };
      if (name === "collaborations.start")
        return { task: { id: "t_nw", group_id: "g_nw" } };
      return null;
    });
    await flush();

    // Only one New collaboration option appears regardless of how many Team Workspaces exist.
    expect(screen.getAllByRole("radio", { name: /New collaboration/ })).toHaveLength(1);
    expect(screen.queryByTestId("collab-forward-new-workspace")).toBeNull();

    // Selecting New collaboration shows the Team workspace dropdown defaulting to the first workspace.
    await user().click(screen.getByRole("radio", { name: /New collaboration/ }));
    await flush();
    const trigger = screen.getByRole("button", { name: /Team workspace/ });
    expect(trigger.textContent).toContain("Acme");

    // Pick a teammate in Acme, then switch to Northwind: Acme's pick does not carry into Northwind, so Send disables until a Northwind teammate is picked.
    await user().click(screen.getByTestId("people-together-with"));
    await user().click(
      await screen.findByRole("menuitemcheckbox", { name: "Lin Chen" })
    );
    await user().keyboard("{Escape}");
    expect(screen.getByRole("button", { name: /Send/ })).toHaveProperty(
      "disabled",
      false
    );

    await user().click(trigger);
    await user().click(await screen.findByRole("option", { name: "Northwind" }));
    await flush();
    expect(trigger.textContent).toContain("Northwind");
    expect(screen.getByRole("button", { name: /Send/ })).toHaveProperty(
      "disabled",
      true
    );

    await user().click(screen.getByTestId("people-together-with"));
    await user().click(
      await screen.findByRole("menuitemcheckbox", { name: "Mei Zhou" })
    );
    await user().keyboard("{Escape}");
    await user().click(screen.getByRole("button", { name: /Send/ }));
    await flush();

    expect(core.sentTo("collaborations.start")).toEqual([
      expect.objectContaining({
        workspace: "ws_northwind",
        people: ["u_mei"],
      }),
    ]);
    expect(onClose).toHaveBeenCalled();
  });

  it("keeps the workspace dropdown unlocked after a failed forward while still reusing the started task on retry", async () => {
    let forwards = 0;
    const { core, onClose } = mountDualTeams((name) => {
      if (name === "collaborations.forwardTargets") return { targets: [] };
      if (name === "collaborations.start")
        return { task: { id: "t_acme", group_id: "g_acme_new" } };
      if (name === "collaborations.forward" && forwards++ === 0)
        throw Object.assign(new Error("too large"), {
          code: "file_too_large",
          status: 413,
        });
      return null;
    });
    await flush();

    await user().click(screen.getByTestId("people-together-with"));
    await user().click(
      await screen.findByRole("menuitemcheckbox", { name: "Lin Chen" })
    );
    await user().keyboard("{Escape}");
    await user().click(screen.getByRole("button", { name: /Send/ }));
    await flush();
    expect(onClose).not.toHaveBeenCalled();

    const trigger = screen.getByRole("button", { name: /Team workspace/ });
    expect(trigger).toHaveProperty("disabled", false);
    expect(screen.getByTestId("people-together-with")).toHaveProperty("disabled", true);

    // Switching to another workspace unlocks its teammate picker; switching back re-locks Acme and reuses t_acme on retry.
    await user().click(trigger);
    await user().click(await screen.findByRole("option", { name: "Northwind" }));
    await flush();
    expect(screen.getByTestId("people-together-with")).toHaveProperty(
      "disabled",
      false
    );

    await user().click(trigger);
    await user().click(await screen.findByRole("option", { name: "Acme" }));
    await flush();
    expect(screen.getByTestId("people-together-with")).toHaveProperty("disabled", true);

    await user().click(
      screen.getByRole("checkbox", { name: /Include 2 attached files/ })
    );
    await user().click(screen.getByRole("button", { name: /Send/ }));
    await flush();
    expect(core.sentTo("collaborations.start")).toHaveLength(1);
    expect(core.sentTo("collaborations.forward")).toEqual([
      expect.objectContaining({ task: "t_acme" }),
      expect.objectContaining({ task: "t_acme", attachments: [] }),
    ]);
    expect(onClose).toHaveBeenCalled();
  });

  it("starts a fresh task in another workspace after a failed forward in the first workspace", async () => {
    let starts = 0;
    let forwards = 0;
    const { core, onClose } = mountDualTeams((name) => {
      if (name === "collaborations.forwardTargets") return { targets: [] };
      if (name === "collaborations.start") {
        starts += 1;
        return {
          task: {
            id: starts === 1 ? "t_acme" : "t_nw",
            group_id: starts === 1 ? "g_acme_new" : "g_nw_new",
          },
        };
      }
      if (name === "collaborations.forward" && forwards++ === 0)
        throw Object.assign(new Error("too large"), {
          code: "file_too_large",
          status: 413,
        });
      return null;
    });
    await flush();

    await user().click(screen.getByTestId("people-together-with"));
    await user().click(
      await screen.findByRole("menuitemcheckbox", { name: "Lin Chen" })
    );
    await user().keyboard("{Escape}");
    await user().click(screen.getByRole("button", { name: /Send/ }));
    await flush();
    expect(onClose).not.toHaveBeenCalled();

    // Switch to Northwind after Acme's forward failed and send there with a new start key.
    await user().click(screen.getByRole("button", { name: /Team workspace/ }));
    await user().click(await screen.findByRole("option", { name: "Northwind" }));
    await flush();
    await user().click(screen.getByTestId("people-together-with"));
    await user().click(
      await screen.findByRole("menuitemcheckbox", { name: "Mei Zhou" })
    );
    await user().keyboard("{Escape}");
    await user().click(screen.getByRole("button", { name: /Send/ }));
    await flush();

    const startCalls = core.sentTo("collaborations.start") as Array<{
      workspace: string;
      people: string[];
      key: string;
    }>;
    expect(startCalls).toEqual([
      expect.objectContaining({ workspace: "ws_acme", people: ["u_lin"] }),
      expect.objectContaining({ workspace: "ws_northwind", people: ["u_mei"] }),
    ]);
    expect(startCalls[1]?.key).not.toBe(startCalls[0]?.key);
    expect(core.sentTo("collaborations.forward")).toEqual([
      expect.objectContaining({ task: "t_acme" }),
      expect.objectContaining({ task: "t_nw" }),
    ]);
    expect(onClose).toHaveBeenCalled();
  });
});
