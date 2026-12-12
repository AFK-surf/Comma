import { describe, expect, it, vi } from "vitest";
import type { ProductInboxItem, WorkspacesValue } from "@comma/core/contract";
import {
  backgroundWorkspaces,
  handleNotchTaskOpen,
  runningListItems,
  withWorkspaceLabels,
  notchStepFeedTasks,
  toNotchCollaborativeTaskItems,
  toNotchLoopTaskItems,
  toNotchTaskItems,
  withWorkerSteps,
} from "../NotchTaskSync";
import type { TaskViewModel } from "../useWorkspaceTasks";

describe("toNotchTaskItems", () => {
  it("projects only in-progress one-shot tasks into the native Notch contract", () => {
    expect(
      toNotchTaskItems([
        task("running", "in_progress", 20),
        { ...task("collab", "in_progress", 25), together: ["u1", "u2"] },
        task("review", "needs_review", 10),
        task("done", "done", 5),
      ])
    ).toEqual([
      {
        conversationId: "conversation-running",
        groupId: "group-1",
        id: "running",
        status: "in_progress",
        subtitle: "",
        title: "Task running",
        updatedAt: 20,
        workspaceId: "workspace-1",
      },
    ]);
  });

  it("uses normalized latestAgentText when no live step is available, and hides empty or title-duplicate text", () => {
    const longProgress = `  ${"a".repeat(199)}🚀tail  `;
    expect(
      toNotchTaskItems([
        {
          ...task("with-text", "in_progress", 40),
          latestAgentText: "  Checking\n\tbuild   logs  ",
        },
        {
          ...task("dup-title", "in_progress", 30),
          latestAgentText: "  task   dup-title \n",
        },
        {
          ...task("blank", "in_progress", 20),
          latestAgentText: "   \n\t  ",
        },
        {
          ...task("long", "in_progress", 10),
          latestAgentText: longProgress,
        },
      ]).map(({ id, subtitle, progressText }) => ({ id, subtitle, progressText }))
    ).toEqual([
      {
        id: "with-text",
        subtitle: "Checking build logs",
        progressText: "Checking build logs",
      },
      { id: "dup-title", subtitle: "", progressText: undefined },
      { id: "blank", subtitle: "", progressText: undefined },
      {
        id: "long",
        subtitle: `${"a".repeat(199)}🚀`,
        progressText: `${"a".repeat(199)}🚀`,
      },
    ]);
  });

  it("carries when each Task's run started, so a dismissed row comes back at the next run", () => {
    expect(
      toNotchTaskItems([{ ...task("running", "in_progress", 20), runStartedAt: 15 }])
    ).toMatchObject([{ id: "running", runStartedAt: 15 }]);
  });

  it("returns an empty projection when no task is in progress", () => {
    expect(toNotchTaskItems([task("review", "needs_review", 10)])).toEqual([]);
  });

  it("lists at most twenty running Tasks, the most recently updated first", () => {
    const many = Array.from({ length: 25 }, (_, n) =>
      task(`t${n + 1}`, "in_progress", n + 1)
    );

    const ids = toNotchTaskItems(many).map((item) => item.id);
    expect(ids).toHaveLength(20);
    expect(ids[0]).toBe("t25");
    expect(ids.at(-1)).toBe("t6");
  });

  it("prefers a valid live Worker step over latestAgentText and falls back when the step is blank or duplicates the title", () => {
    const tasks = toNotchTaskItems([
      {
        ...task("live", "in_progress", 40),
        latestAgentText: "Drafting summary",
      },
      {
        ...task("blank-step", "in_progress", 30),
        latestAgentText: "Checking logs",
      },
      {
        ...task("dup-step", "in_progress", 20),
        latestAgentText: "Running suite",
      },
      task("empty", "in_progress", 10),
    ]);
    const steps = new Map([
      ["live", "  Read\nSKILL.md  "],
      ["blank-step", "  \n\t "],
      ["dup-step", "Task dup-step"],
    ]);

    expect(
      withWorkerSteps(tasks, steps).map(({ id, subtitle, progressText }) => ({
        id,
        subtitle,
        progressText,
      }))
    ).toEqual([
      { id: "live", subtitle: "Read SKILL.md", progressText: "Read SKILL.md" },
      { id: "blank-step", subtitle: "Checking logs", progressText: "Checking logs" },
      { id: "dup-step", subtitle: "Running suite", progressText: "Running suite" },
      { id: "empty", subtitle: "", progressText: undefined },
    ]);
  });

  it("follows at most two running Tasks, the most recently updated first", () => {
    const tasks = toNotchTaskItems([
      task("a", "in_progress", 10),
      task("b", "in_progress", 30),
      task("c", "in_progress", 20),
    ]);

    expect(notchStepFeedTasks(tasks).map((item) => item.id)).toEqual(["b", "c"]);
  });

  it("includes background running Tasks in step feeds without stealing watched primary feeds", () => {
    const primaryRunning = toNotchTaskItems([task("primary-1", "in_progress", 10)]);
    const primaryCollab = toNotchCollaborativeTaskItems([
      { ...task("primary-collab", "in_progress", 20), together: ["u1", "u2"] },
    ]);
    const background = runningListItems({
      source: "live-sync",
      items: [
        inboxItem("bg-newest", "in_progress", 100),
        inboxItem("bg-older", "in_progress", 50),
      ],
    });

    // When a Task list in the active workspace is watched, keep its feeds first and fill remaining slots.
    expect(
      notchStepFeedTasks(primaryRunning, primaryCollab, background, {
        preferPrimary: true,
      }).map((item) => item.id)
    ).toEqual(["primary-1", "primary-collab"]);
    expect(
      notchStepFeedTasks(primaryRunning, [], background, {
        preferPrimary: true,
      }).map((item) => item.id)
    ).toEqual(["primary-1", "bg-newest"]);

    // When not watched (Notch only), rank all one-shot running Tasks globally newest-first.
    expect(
      notchStepFeedTasks(primaryRunning, primaryCollab, background, {
        preferPrimary: false,
      }).map((item) => item.id)
    ).toEqual(["bg-newest", "bg-older"]);
  });

  it("never lists a Loop, and follows an active Loop's Worker after the running Tasks for the Task cards", () => {
    const all = [
      task("one-shot", "in_progress", 10),
      { ...task("loop-active", "loops", 30), loop: loop("active") },
      { ...task("loop-paused", "loops", 40), loop: loop("paused") },
      { ...task("loop-pending", "loops", 50), loop: loop("pending") },
    ];
    const running = toNotchTaskItems(all);
    const loops = toNotchLoopTaskItems(all);

    expect(running.map((item) => item.id)).toEqual(["one-shot"]);
    expect(loops.map((item) => item.id)).toEqual(["loop-active"]);
    expect(notchStepFeedTasks(running, loops).map((item) => item.id)).toEqual([
      "one-shot",
      "loop-active",
    ]);
  });

  it("never lists a Collaborative Task, and follows active Collaborative Tasks and Loops newest-first after running Tasks for Task cards", () => {
    const all = [
      task("one-shot", "in_progress", 5),
      { ...task("collab-old", "in_progress", 10), together: ["u1", "u2"] },
      { ...task("loop-new", "loops", 40), loop: loop("active") },
      { ...task("collab-new", "in_progress", 50), together: ["u1", "u3"] },
      { ...task("collab-done", "done", 60), together: ["u1", "u4"] },
    ];
    const running = toNotchTaskItems(all);
    const collaborative = toNotchCollaborativeTaskItems(all);
    const loops = toNotchLoopTaskItems(all);

    expect(running.map((item) => item.id)).toEqual(["one-shot"]);
    expect(collaborative.map((item) => item.id)).toEqual(["collab-new", "collab-old"]);
    expect(
      notchStepFeedTasks(running, [...collaborative, ...loops]).map((item) => item.id)
    ).toEqual(["one-shot", "collab-new"]);
  });

  it("closes the Notch, focuses Comma, works in the task's workspace, and opens its chat", () => {
    const done: string[] = [];
    const close = vi.fn();
    const focusMainWindow = vi.fn();
    const selectWorkspace = vi.fn((workspace: string) =>
      done.push(`select ${workspace}`)
    );
    const navigate = vi.fn(() => done.push("navigate"));
    const tasks = toNotchTaskItems([task("running", "in_progress", 20)]);

    expect(
      handleNotchTaskOpen(
        {
          payload: { action: "task:open", value: "running" },
          type: "action",
        },
        tasks,
        { close, focusMainWindow, navigate, selectWorkspace }
      )
    ).toBe(true);
    expect(close).toHaveBeenCalledOnce();
    expect(focusMainWindow).toHaveBeenCalledOnce();
    expect(navigate).toHaveBeenCalledWith(tasks[0]);
    expect(done).toEqual(["select workspace-1", "navigate"]);
  });

  it("ignores task actions that do not identify a current Notch task", () => {
    const actions = {
      close: vi.fn(),
      focusMainWindow: vi.fn(),
      navigate: vi.fn(),
      selectWorkspace: vi.fn(),
    };

    expect(
      handleNotchTaskOpen(
        {
          payload: { action: "task:open", value: "stale-task" },
          type: "action",
        },
        [],
        actions
      )
    ).toBe(false);
    expect(actions.close).not.toHaveBeenCalled();
    expect(actions.focusMainWindow).not.toHaveBeenCalled();
    expect(actions.navigate).not.toHaveBeenCalled();
  });
});

const label = (workspace: string, text: string) => `${workspace} · ${text}`;

describe("the Notch with several workspaces", () => {
  const value: WorkspacesValue = {
    status: "ready",
    activeWorkspaceId: "workspace-1",
    workspaces: [
      { id: "workspace-1", groupId: "group-1", name: "Ada", kind: "standard" },
      {
        id: "workspace-2",
        groupId: "group-2",
        name: "Team",
        kind: "team",
        orgName: "Acme",
      },
    ],
  };

  it("follows the other workspaces' Task lists only while the account has several", () => {
    expect(backgroundWorkspaces(value, "workspace-1")).toEqual(["workspace-2"]);
    expect(
      backgroundWorkspaces(
        { ...value, workspaces: value.workspaces.slice(0, 1) },
        "workspace-1"
      )
    ).toEqual([]);
    expect(backgroundWorkspaces(value, undefined)).toEqual([]);
  });

  it("omits the personal prefix, keeps team workspace names, and shares progress selection for background lists", () => {
    const others = runningListItems({
      source: "live-sync",
      items: [
        {
          ...inboxItem("team-progress", "in_progress", 35),
          latestAgentText: "  Syncing\nrelease notes ",
        },
        {
          ...inboxItem("team-same-name", "in_progress", 32),
          latestAgentText: "Acme",
        },
        inboxItem("team-empty", "in_progress", 30),
        inboxItem("team-done", "done", 40),
        {
          ...inboxItem("team-collaborative", "in_progress", 50),
          together: ["u1", "u2"],
        },
      ],
    });
    expect(others.map(({ id, subtitle }) => ({ id, subtitle }))).toEqual([
      { id: "team-progress", subtitle: "Syncing release notes" },
      { id: "team-same-name", subtitle: "Acme" },
      { id: "team-empty", subtitle: "" },
    ]);

    const own = toNotchTaskItems([
      {
        ...task("personal-progress", "in_progress", 25),
        latestAgentText: "Reviewing diff",
      },
      task("personal-empty", "in_progress", 20),
    ]);
    expect(
      withWorkspaceLabels([...own, ...others], value, label).map(
        ({ id, subtitle, progressText }) => ({ id, subtitle, progressText })
      )
    ).toEqual([
      {
        id: "personal-progress",
        subtitle: "Reviewing diff",
        progressText: "Reviewing diff",
      },
      { id: "personal-empty", subtitle: "", progressText: undefined },
      {
        id: "team-progress",
        subtitle: "Acme · Syncing release notes",
        progressText: "Syncing release notes",
      },
      { id: "team-same-name", subtitle: "Acme", progressText: undefined },
      { id: "team-empty", subtitle: "Acme", progressText: undefined },
    ]);
    expect(
      withWorkspaceLabels(
        own,
        { ...value, workspaces: value.workspaces.slice(0, 1) },
        label
      )
    ).toBe(own);
  });
});

function inboxItem(
  id: string,
  statusBucket: "in_progress" | "done",
  updatedAt: number
): ProductInboxItem {
  return {
    conversationId: `conversation-${id}`,
    groupId: "group-2",
    id,
    kind: "agent_task",
    source: "salix.conversation",
    status: "active",
    statusBucket,
    title: `Task ${id}`,
    updatedAt,
    workspaceId: "workspace-2",
    workspaceName: "Team",
  };
}

function loop(state: "active" | "paused" | "pending") {
  return { state, startedAt: 1, wakeCount: 1 };
}

function task(
  id: string,
  statusBucket: TaskViewModel["statusBucket"],
  updatedAt: number
): TaskViewModel {
  return {
    activityStatus: id,
    conversationId: `conversation-${id}`,
    groupId: "group-1",
    id,
    messages: [],
    origin: undefined,
    statusBucket,
    title: `Task ${id}`,
    updatedAt,
    workspaceId: "workspace-1",
  };
}
