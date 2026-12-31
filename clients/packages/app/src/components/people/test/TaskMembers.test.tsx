import { flush } from "@comma/test-utils/fake-clock";
import { render, screen } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import {
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
  RouterProvider,
} from "@tanstack/react-router";
import { Toaster } from "@comma/ui/components/toast";
import userEvent from "@testing-library/user-event";
import { describe, expect, it, vi } from "vitest";
import { CommaAuthContext, type CommaAuthContextValue } from "../../auth-context";
import { TaskMembers } from "../TaskMembers";

const user = () => userEvent.setup({ advanceTimers: vi.advanceTimersByTime });

const png = new Uint8Array([137, 80, 78, 71]);

const authValue = {
  apiBaseUrl: "https://comma.test",
  authenticated: true,
  avatarRevision: "avt_self",
  userId: "u_me",
  userEmail: "me@example.com",
  userDisplayName: "Me",
  signOut: vi.fn(),
} as unknown as CommaAuthContextValue;

describe("TaskMembers avatars", () => {
  it("loads avatars for the host and People members on both the stack trigger and popover list", async () => {
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace")
          return {
            status: "ready",
            workspace: { id: "w_me", groupId: "g_me", name: "Mine" },
            selected: true,
          };
        if (topic.topic === "taskMembers")
          return {
            members: [
              {
                person: { id: "u_cat", name: "CatsJuice", avatar_id: "avt_cat" },
                status: "active",
              },
              {
                person: null,
                invited_email: "guest@example.com",
                status: "invited",
              },
              {
                person: { id: "u_dec", name: "Declined User", avatar_id: null },
                status: "declined",
              },
              {
                person: { id: "u_left", name: "Left User", avatar_id: null },
                status: "left",
              },
            ],
          };
        if (topic.topic === "taskRequests")
          return {
            workspace: "w_me",
            incoming: [],
            grants: [],
            targets: [],
            sent: [],
            links: [],
            own: "review",
            people: [
              {
                id: "u_cat",
                name: "CatsJuice",
                email: "cat@example.com",
                avatar: {
                  source: "target-avatar",
                  grant: "trg_1",
                  revision: "avt_cat",
                },
                sends: null,
                receives: [],
                waiting: null,
                lastAt: null,
                lastTitle: null,
              },
            ],
            error: false,
          };
        return undefined;
      },
      calls: (name) =>
        name === "files.read" ? { bytes: png, type: "image/png" } : null,
    });

    const root = createRootRoute({
      component: () => (
        <CommaAuthContext.Provider value={authValue}>
          {core.wrap(
            <TaskMembers
              conversationId="cnv_1"
              groupId="g_me"
              together
              workspaceId="w_me"
            />
          )}
        </CommaAuthContext.Provider>
      ),
    });
    const router = createRouter({
      routeTree: root.addChildren([
        createRoute({ getParentRoute: () => root, path: "/", component: () => null }),
      ]),
      history: createMemoryHistory({ initialEntries: ["/"] }),
    });

    render(<RouterProvider router={router} />);
    await flush();

    // Both host ("avatar") and People member ("target-avatar") are requested.
    expect(core.sentTo("files.read")).toEqual(
      expect.arrayContaining([
        { source: "avatar", revision: "avt_self" },
        { source: "target-avatar", grant: "trg_1", revision: "avt_cat" },
      ])
    );

    const trigger = screen.getByTestId("task-members-trigger");
    expect(trigger.querySelectorAll("img")).toHaveLength(2);
    // The email seat's face is a person, not the letter @.
    expect(trigger).not.toHaveTextContent("@");
    expect(trigger.querySelectorAll("svg").length).toBeGreaterThan(0);

    await user().click(trigger);
    await flush();
    const list = screen.getByTestId("task-members-list");
    expect(list.querySelectorAll("img")).toHaveLength(2);
    expect(list).toHaveTextContent("CatsJuice");
    expect(list).toHaveTextContent("guest@example.com");
    // Who is in it: the host, who joined, and who has not joined yet (said in a word). Who declined or left is not.
    expect(
      screen.getAllByTestId("task-member").map((row) => row.getAttribute("data-status"))
    ).toEqual(["host", "active", "invited"]);
    expect(list).toHaveTextContent("Pending");
    expect(list).not.toHaveTextContent("Declined User");
    expect(list).not.toHaveTextContent("Left User");
    // A personal workspace's Task together says nothing of a team bill.
    expect(screen.queryByTestId("task-members-billing")).toBeNull();
  });

  it("exposes Leave task directly in the members popover for a participant without an overflow menu", async () => {
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace")
          return {
            status: "ready",
            workspace: { id: "w_me", groupId: "g_me", name: "Mine" },
            selected: true,
          };
        if (topic.topic === "collaborations")
          return {
            items: [
              {
                id: "col_1",
                status: "active",
                title: "Shared",
                host: { id: "u_host", name: "Host Person", avatar_id: null },
                task: {
                  id: "cnv_shared",
                  group_id: "g_host",
                  title: "Shared",
                  status: "active",
                },
                members: [
                  {
                    person: { id: "u_me", name: "Me", avatar_id: "avt_self" },
                    status: "active",
                  },
                ],
              },
            ],
          };
        if (topic.topic === "taskRequests")
          return {
            workspace: "w_me",
            incoming: [],
            grants: [],
            targets: [],
            sent: [],
            links: [],
            own: "review",
            people: [],
            error: false,
          };
        return undefined;
      },
      calls: () => null,
    });

    const root = createRootRoute({
      component: () => (
        <CommaAuthContext.Provider value={authValue}>
          {core.wrap(
            <TaskMembers
              conversationId="cnv_shared"
              groupId="g_host"
              together
              workspaceId="w_host"
            />
          )}
        </CommaAuthContext.Provider>
      ),
    });
    const router = createRouter({
      routeTree: root.addChildren([
        createRoute({ getParentRoute: () => root, path: "/", component: () => null }),
      ]),
      history: createMemoryHistory({ initialEntries: ["/"] }),
    });

    render(<RouterProvider router={router} />);
    await flush();

    await user().click(screen.getByTestId("task-members-trigger"));
    await flush();

    const leaveButton = screen.getByTestId("task-members-leave");
    expect(leaveButton).toHaveTextContent("Leave task");
    expect(screen.queryByRole("button", { name: /Actions for/i })).toBeNull();

    await user().click(leaveButton);
    await flush();
    expect(screen.getByText("Leave “Shared”?")).toBeTruthy();
  });

  it("tells a member of a Team Workspace's Task together that the host's workspace and cap pay for it", async () => {
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace")
          return {
            status: "ready",
            workspace: { id: "w_me", groupId: "g_me", name: "Team", kind: "team" },
            selected: true,
          };
        if (topic.topic === "collaborations")
          return {
            items: [
              {
                id: "col_1",
                status: "active",
                host: { id: "u_host", name: "Host Person", avatar_id: null },
                task: { id: "cnv_shared", group_id: "g_host", title: "Shared" },
                members: [
                  {
                    person: { id: "u_me", name: "Me", avatar_id: null },
                    status: "active",
                  },
                ],
              },
            ],
          };
        return undefined;
      },
      calls: () => null,
    });
    const root = createRootRoute({
      component: () => (
        <CommaAuthContext.Provider value={authValue}>
          {core.wrap(
            <TaskMembers
              conversationId="cnv_shared"
              groupId="g_host"
              together
              workspaceId="w_host"
            />
          )}
        </CommaAuthContext.Provider>
      ),
    });
    const router = createRouter({
      routeTree: root.addChildren([
        createRoute({ getParentRoute: () => root, path: "/", component: () => null }),
      ]),
      history: createMemoryHistory({ initialEntries: ["/"] }),
    });
    render(<RouterProvider router={router} />);
    await flush();
    expect(screen.getByTestId("task-members-billing")).toHaveTextContent(
      "Usage is billed to the host's team workspace and counts toward the host's monthly cap."
    );
  });
});

/** One of the host's People, as `taskRequests` lists them. */
const person = (id: string, name: string) => ({
  id,
  name,
  email: `${id}@example.com`,
  avatar: null,
  sends: null,
  receives: [],
  waiting: null,
  lastAt: null,
  lastTitle: null,
});

describe("TaskMembers in a Team Workspace's Task that takes people after it starts", () => {
  // Eleven people in it besides the host, so twelve with the host: more than the faces show.
  const inIt = Array.from({ length: 11 }, (_, i) => ({
    person: { id: `u_in${i}`, name: `Member ${i}`, avatar_id: null },
    status: i % 3 === 0 ? "invited" : "active",
  }));

  function setup({
    membership = { open: true, limit: 50, count: 11 },
    add = () => null,
  }: {
    membership?: { open: boolean; limit: number; count: number } | null;
    add?: () => unknown;
  } = {}) {
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "workspace")
          return {
            status: "ready",
            workspace: { id: "w_me", groupId: "g_me", name: "Team", kind: "team" },
            selected: true,
          };
        if (topic.topic === "taskMembers") return { members: inIt, membership };
        if (topic.topic === "taskRequests")
          return {
            workspace: "w_me",
            incoming: [],
            grants: [],
            targets: [],
            sent: [],
            links: [],
            own: "review",
            people: [
              person("u_in0", "Member 0"),
              person("u_lin", "Lin"),
              person("u_sam", "Sam"),
            ],
            error: false,
          };
        return undefined;
      },
      calls: (name) => (name === "collaborations.add" ? add() : null),
    });
    const root = createRootRoute({
      component: () => (
        <CommaAuthContext.Provider value={authValue}>
          {core.wrap(
            <>
              <TaskMembers
                conversationId="cnv_1"
                groupId="g_me"
                together
                workspaceId="w_me"
              />
              <Toaster />
            </>
          )}
        </CommaAuthContext.Provider>
      ),
    });
    const router = createRouter({
      routeTree: root.addChildren([
        createRoute({ getParentRoute: () => root, path: "/", component: () => null }),
      ]),
      history: createMemoryHistory({ initialEntries: ["/"] }),
    });
    render(<RouterProvider router={router} />);
    return core;
  }

  it("says how many are in it beside the faces, and lists them all", async () => {
    setup();
    await flush();
    expect(screen.getByTestId("task-members-count")).toHaveTextContent("12 members");
    expect(screen.getByTestId("task-members-billing")).toHaveTextContent(
      "Usage is billed to your team workspace and counts toward your monthly cap."
    );
    await user().click(screen.getByTestId("task-members-trigger"));
    await flush();
    expect(screen.getAllByTestId("task-member")).toHaveLength(12);
    expect(screen.getByTestId("task-members-spots")).toHaveTextContent(
      "39 spots left of 50"
    );
  });

  it("adds people of People not in it yet, at most as many as there is room for", async () => {
    const core = setup({ membership: { open: true, limit: 50, count: 49 } });
    await flush();
    await user().click(screen.getByTestId("task-members-trigger"));
    await flush();
    await user().click(screen.getByTestId("task-members-add"));
    await flush();

    // Before anyone is picked: who is added works on the host's bill.
    expect(screen.getByTestId("task-members-add-billing")).toHaveTextContent(
      "Usage is billed to your team workspace and counts toward your monthly cap."
    );
    // Someone already in it is not offered; one spot left takes one person.
    expect(screen.queryByRole("menuitemcheckbox", { name: "Member 0" })).toBeNull();
    await user().click(screen.getByRole("menuitemcheckbox", { name: "Lin" }));
    expect(screen.getByRole("menuitemcheckbox", { name: "Sam" })).toHaveAttribute(
      "aria-disabled",
      "true"
    );
    await user().click(screen.getByTestId("task-members-add-confirm"));
    await flush();

    expect(core.sentTo("collaborations.add")).toEqual([
      { workspace: "w_me", task: "cnv_1", people: ["u_lin"] },
    ]);
    expect(await screen.findByText("Invited 1 person to the task.")).toBeTruthy();
  });

  it("says why people were not added, in words", async () => {
    setup({
      add: () => {
        throw { code: "member_limit_reached", status: 409, detail: { limit: 50 } };
      },
    });
    await flush();
    await user().click(screen.getByTestId("task-members-trigger"));
    await flush();
    await user().click(screen.getByTestId("task-members-add"));
    await flush();
    await user().click(screen.getByRole("menuitemcheckbox", { name: "Sam" }));
    await user().click(screen.getByTestId("task-members-add-confirm"));
    await flush();
    expect(
      await screen.findByText("This task can have at most 50 people besides you.")
    ).toBeTruthy();
  });

  it("offers no adding in a Task whose members are fixed", async () => {
    setup({ membership: { open: false, limit: 7, count: 7 } });
    await flush();
    await user().click(screen.getByTestId("task-members-trigger"));
    await flush();
    expect(screen.queryByTestId("task-members-add")).toBeNull();
  });

  it("drops a picked colleague who becomes blocked before submitting and disables confirm when none remain", async () => {
    const core = setup();
    await flush();
    await user().click(screen.getByTestId("task-members-trigger"));
    await flush();
    await user().click(screen.getByTestId("task-members-add"));
    await flush();

    // Pick both Lin and Sam while unblocked.
    await user().click(screen.getByRole("menuitemcheckbox", { name: "Lin" }));
    await user().click(screen.getByRole("menuitemcheckbox", { name: "Sam" }));
    expect(screen.getByTestId("task-members-add-confirm")).toHaveTextContent(
      "Add 2 people"
    );

    // Sam gets blocked while the picker stays open: count updates and only Lin is submitted.
    core.emit("taskRequests", {
      workspace: "w_me",
      incoming: [],
      grants: [],
      targets: [],
      sent: [],
      links: [],
      own: "review",
      people: [
        person("u_in0", "Member 0"),
        person("u_lin", "Lin"),
        { ...person("u_sam", "Sam"), blocked: true },
      ],
      error: false,
    });
    await flush();
    expect(screen.getByTestId("task-members-add-confirm")).toHaveTextContent(
      "Add 1 person"
    );

    // If Lin also becomes blocked, confirm becomes disabled.
    core.emit("taskRequests", {
      workspace: "w_me",
      incoming: [],
      grants: [],
      targets: [],
      sent: [],
      links: [],
      own: "review",
      people: [
        person("u_in0", "Member 0"),
        { ...person("u_lin", "Lin"), blocked: true },
        { ...person("u_sam", "Sam"), blocked: true },
      ],
      error: false,
    });
    await flush();
    expect(screen.getByTestId("task-members-add-confirm")).toBeDisabled();

    // Unblock Lin again (Sam stays blocked) and submit: only Lin is sent.
    core.emit("taskRequests", {
      workspace: "w_me",
      incoming: [],
      grants: [],
      targets: [],
      sent: [],
      links: [],
      own: "review",
      people: [
        person("u_in0", "Member 0"),
        person("u_lin", "Lin"),
        { ...person("u_sam", "Sam"), blocked: true },
      ],
      error: false,
    });
    await flush();
    expect(screen.getByTestId("task-members-add-confirm")).not.toBeDisabled();
    await user().click(screen.getByTestId("task-members-add-confirm"));
    await flush();

    expect(core.sentTo("collaborations.add")).toEqual([
      { workspace: "w_me", task: "cnv_1", people: ["u_lin"] },
    ]);
  });

  it("offers Close collaboration in the host popover footer and confirms before calling onCloseCollaboration", async () => {
    const onCloseCollaboration = vi.fn();
    const core = createScriptedCore();
    core.emit("workspaces", {
      activeWorkspaceId: "w_me",
      workspaces: [
        {
          id: "w_me",
          name: "Acme",
          group_id: "g_me",
          kind: "team",
          org_id: "org_1",
        },
      ],
    });
    core.emit("taskMembers", {
      members: [
        {
          person: { id: "u_in0", name: "Member 0", avatar_id: null },
          status: "active",
        },
      ],
      membership: { open: true, limit: 50, count: 1 },
      error: false,
    });
    core.emit("taskRequests", {
      workspace: "w_me",
      incoming: [],
      grants: [],
      targets: [],
      sent: [],
      links: [],
      own: "review",
      people: [person("u_in0", "Member 0")],
      error: false,
    });
    const root = createRootRoute({
      component: () => (
        <CommaAuthContext.Provider value={authValue}>
          {core.wrap(
            <>
              <TaskMembers
                conversationId="cnv_1"
                groupId="g_me"
                onCloseCollaboration={onCloseCollaboration}
                together
                workspaceId="w_me"
              />
              <Toaster />
            </>
          )}
        </CommaAuthContext.Provider>
      ),
    });
    const router = createRouter({
      routeTree: root.addChildren([
        createRoute({ getParentRoute: () => root, path: "/", component: () => null }),
      ]),
      history: createMemoryHistory({ initialEntries: ["/"] }),
    });
    render(<RouterProvider router={router} />);
    await flush();

    await user().click(screen.getByTestId("task-members-trigger"));
    await flush();
    await user().click(screen.getByTestId("task-members-close"));
    await flush();

    const dialog = screen.getByRole("dialog");
    expect(dialog).toHaveTextContent("Close this collaboration?");
    await user().click(screen.getByRole("button", { name: "Close collaboration" }));
    await flush();

    expect(onCloseCollaboration).toHaveBeenCalledTimes(1);
  });
});
