import type { ProductInboxListResult, TaskSummary } from "@comma/core-client";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { act, renderHook, waitFor } from "@comma/test-utils/render";
import { afterEach, expect, it } from "vitest";
import { messageReading, type ChatMessage } from "@comma/core/chat";
import {
  focusTurnKey,
  selectActivityFocusTarget,
} from "../../thread/activity/activityFocus";
import { useChatCreatedTasks } from "../useChatCreatedTasks";

afterEach(() => localStorage.clear());

const messages: ChatMessage[] = [
  {
    attachments: [],
    blocksKey: undefined,
    clientRequestId: undefined,
    createdAt: 1,
    createdBy: undefined,
    delivery: "sent",
    error: undefined,
    messageId: "message",
    parts: [],
    refs: [{ kind: "agent_task", conversationId: "task", title: "Message title" }],
    createdTasks: [{ conversationId: "task", title: "Message title" }],
    role: "assistant",
    source: "server",
    status: "completed",
    text: "",
  },
];
const summary: TaskSummary = {
  id: "task",
  group_id: "group",
  kind: "agent_task",
  status: "ready_for_review",
  title: "Current title",
  updated_at: 2,
  archive_availability: { allowed: true, reason: null },
};
const list: ProductInboxListResult = {
  activeWorkspaceId: "workspace",
  source: "live-sync",
  items: [
    {
      id: "task",
      conversationId: "task",
      groupId: "group",
      kind: "agent_task",
      workspaceId: "workspace",
      workspaceName: "Workspace",
      source: "salix.conversation",
      status: "ready_for_review",
      title: "Current title",
      updatedAt: 2,
      archiveVersion: 2,
      archiveAvailability: { allowed: true, reason: null },
    },
  ],
};

function render(summaries: TaskSummary[] | undefined, transcript = messages) {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "tasks"
        ? list
        : topic.topic === "taskSummaries" && summaries
          ? { summaries }
          : undefined,
  });
  const hook = renderHook(
    () => useChatCreatedTasks({ groupId: "group", messages: transcript }),
    {
      wrapper: ({ children }) => core.wrap(children),
    }
  );
  return { core, ...hook };
}

it("docks a Task with the core's facts, keeps its object while they hold, and drops it once archived", async () => {
  const { core, result, unmount } = render([summary]);
  await waitFor(() =>
    expect(result.current[0]).toMatchObject({
      title: "Current title",
      archiveVersion: 2,
    })
  );
  const before = result.current;
  // The same facts said again (a read of the list that changed nothing).
  act(() => core.emit("taskSummaries", { summaries: [{ ...summary }] }));
  expect(result.current).toBe(before);

  act(() =>
    core.emit("taskSummaries", {
      summaries: [{ ...summary, status: "archived", updated_at: 3 }],
    })
  );
  await waitFor(() => expect(result.current).toEqual([]));
  unmount();
});

it("lets a Task that ended leave by itself, and docks it again when it runs again", async () => {
  const { core, result, unmount } = render([summary]);
  await waitFor(() => expect(result.current).toHaveLength(1));

  for (const status of ["completed", "cancelled"]) {
    act(() =>
      core.emit("taskSummaries", { summaries: [{ ...summary, status, updated_at: 3 }] })
    );
    await waitFor(() => expect(result.current).toEqual([]));
    act(() =>
      core.emit("taskSummaries", {
        summaries: [{ ...summary, status: "active", updated_at: 4, run_started_at: 4 }],
      })
    );
    await waitFor(() =>
      expect(result.current[0]).toMatchObject({ statusBucket: "in_progress" })
    );
  }
  unmount();
});

it("keeps a Task that failed docked", async () => {
  const { core, result, unmount } = render([summary]);
  await waitFor(() => expect(result.current).toHaveLength(1));

  act(() =>
    core.emit("taskSummaries", {
      summaries: [{ ...summary, status: "failed", updated_at: 3 }],
    })
  );
  await waitFor(() =>
    expect(result.current[0]).toMatchObject({ statusBucket: "cancelled" })
  );
  unmount();
});

it("says why a Task in progress does not run once its Loop stopped", async () => {
  const loop = { state: "active" as const, startedAt: 1, wakeCount: 1 };
  const running = { ...summary, status: "active", loop };
  const { core, result, unmount } = render([running]);
  await waitFor(() =>
    expect(result.current[0]).toMatchObject({
      statusBucket: "loops",
      loopStop: undefined,
    })
  );

  act(() =>
    core.emit("taskSummaries", {
      summaries: [
        {
          ...running,
          updated_at: 3,
          loop: { ...loop, state: "paused", reason: "undeliverable" },
        },
      ],
    })
  );
  await waitFor(() =>
    expect(result.current[0]).toMatchObject({
      statusBucket: "loops",
      loopStop: { text: "Stopped · couldn’t reach this task", failed: true },
    })
  );
  unmount();
});

it("reports loopStanding for active and pending Loop Tasks and clears it when paused", async () => {
  const scheduledLoop = {
    state: "active" as const,
    startedAt: 1,
    wakeCount: 2,
    cadence: {
      cron: "0 9 * * *",
      pattern: { kind: "daily" as const, hour: 9, minute: 0 },
    },
    nextRunAt: Date.UTC(2026, 10, 22, 1, 0),
  };
  const { core, result, unmount } = render([
    { ...summary, status: "active", loop: scheduledLoop },
  ]);
  await waitFor(() =>
    expect(result.current[0]).toMatchObject({
      statusBucket: "loops",
      loopStop: undefined,
      loopStanding: {
        kind: "scheduled",
        text: expect.stringContaining("9:00"),
        nextRunText: expect.stringContaining("Next run"),
      },
    })
  );

  act(() =>
    core.emit("taskSummaries", {
      summaries: [
        {
          ...summary,
          status: "active",
          updated_at: 4,
          loop: { ...scheduledLoop, state: "pending" },
        },
      ],
    })
  );
  await waitFor(() =>
    expect(result.current[0]).toMatchObject({
      statusBucket: "loops",
      loopStanding: { kind: "pending", text: "Setting up" },
    })
  );

  act(() =>
    core.emit("taskSummaries", {
      summaries: [
        {
          ...summary,
          status: "active",
          updated_at: 5,
          loop: { ...scheduledLoop, state: "paused", reason: "quota" },
        },
      ],
    })
  );
  await waitFor(() =>
    expect(result.current[0]).toMatchObject({
      statusBucket: "loops",
      loopStop: { text: "Paused · usage limit reached", failed: false },
    })
  );
  expect(result.current[0]?.loopStanding).toBeUndefined();
  unmount();
});

it("withholds archive permission while the core does not confirm the facts", async () => {
  const { archive_availability: _, ...unconfirmed } = summary;
  const { result, unmount } = render([unconfirmed]);
  await waitFor(() =>
    expect(result.current[0]).toMatchObject({ title: "Current title" })
  );
  expect(result.current[0]?.archiveVersion).toBeUndefined();
  unmount();
});

it("docks the Task a person's Quick Chat started, revealed at that message's own turn", async () => {
  const { createdTasks: _, ...agentMessage } = messages[0]!;
  // As the core hands it over: the person's words, then the Task they started.
  const spoken: ChatMessage = {
    ...agentMessage,
    messageId: "spoken",
    messageType: "quick_chat",
    parts: [
      { kind: "markdown", text: "Book a table" },
      { kind: "inline-task", task: { conversationId: "task", unavailable: false } },
    ],
    refs: [],
    role: "user",
    text: "Book a table",
  };
  const { result, unmount } = render(
    [summary],
    [{ ...spoken, ...messageReading(spoken) }]
  );
  await waitFor(() =>
    expect(result.current[0]).toMatchObject({
      conversationId: "task",
      messageId: "spoken",
      turnKey: "spoken",
    })
  );
  unmount();
});

/** A message that announces one Task, as the core reads it. */
function announcing(message: ChatMessage, taskId: string): ChatMessage {
  const parts = [
    {
      kind: "inline-task" as const,
      task: { conversationId: taskId, unavailable: false },
    },
  ];
  return { ...message, parts, ...messageReading({ ...message, parts }) };
}

it("names a Quick Chat's Task with the Router's while the Router waits on the Quick Chat", async () => {
  const { createdTasks: _, ...base } = messages[0]!;
  const transcript = [
    { ...base, messageId: "m1", refs: [], role: "user", text: "Plan the trip" },
    announcing(
      { ...base, messageId: "m2", messageType: "quick_chat", refs: [], role: "user" },
      "q"
    ),
    announcing({ ...base, messageId: "m3", refs: [] }, "t"),
  ];
  const running = (id: string): TaskSummary => ({
    ...summary,
    id,
    status: "in_progress",
  });
  const { result, unmount } = render([running("q"), running("t")], transcript);
  await waitFor(() => expect(result.current).toHaveLength(2));

  const target = selectActivityFocusTarget({
    createdTasks: result.current,
    currentTurnKey: focusTurnKey(transcript),
    participantStatus: {
      conversationId: "home",
      participantId: "router",
      state: "active",
      status: "",
      updatedAt: 1,
      waiting: true,
    },
  });
  // The Quick Chat is the Router's current request: its own Task and the one
  // the Router delegated in answer are the turn's.
  expect(target?.tasks.map((task) => task.conversationId)).toEqual(["q", "t"]);
  unmount();
});

it("matches a hosted collaborative Task in an isolated group and keeps its groupId", async () => {
  const collabMessage: ChatMessage = {
    ...messages[0]!,
    messageId: "collab-msg",
    refs: [],
    createdTasks: [
      {
        conversationId: "cnv_collab",
        groupId: "grp_collab_iso",
        title: "Plan launch",
      },
    ],
  };
  const collabList: ProductInboxListResult = {
    activeWorkspaceId: "workspace",
    source: "live-sync",
    items: [
      {
        ...list.items[0]!,
        id: "grp_collab_iso:cnv_collab",
        conversationId: "cnv_collab",
        groupId: "grp_collab_iso",
        status: "in_progress",
        title: "Plan launch",
      },
    ],
  };
  const core = createScriptedCore({
    values: (topic) => (topic.topic === "tasks" ? collabList : undefined),
  });
  const { result, unmount } = renderHook(
    () => useChatCreatedTasks({ groupId: "group", messages: [collabMessage] }),
    { wrapper: ({ children }) => core.wrap(children) }
  );

  await waitFor(() =>
    expect(result.current[0]).toMatchObject({
      conversationId: "cnv_collab",
      groupId: "grp_collab_iso",
      statusBucket: "in_progress",
      title: "Plan launch",
    })
  );
  unmount();
});

it("preserves an isolated collaborative task groupId from the projected list", async () => {
  const collabTranscript: ChatMessage[] = [
    {
      ...messages[0]!,
      messageId: "msg_collab",
      refs: [],
      createdTasks: [
        {
          conversationId: "cnv_collab",
          groupId: "grp_collab_iso",
          title: "Check weather",
        },
      ],
    },
  ];
  const collabList: ProductInboxListResult = {
    activeWorkspaceId: "workspace",
    source: "live-sync",
    items: [
      {
        id: "grp_collab_iso:cnv_collab",
        conversationId: "cnv_collab",
        groupId: "grp_collab_iso",
        kind: "agent_task",
        workspaceId: "workspace",
        workspaceName: "Workspace",
        source: "salix.conversation",
        status: "running",
        title: "Check weather",
        together: ["u_bob"],
        updatedAt: 5,
      },
    ],
  };
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "tasks"
        ? collabList
        : topic.topic === "taskSummaries"
          ? { summaries: [] }
          : undefined,
  });
  const { result, unmount } = renderHook(
    () => useChatCreatedTasks({ groupId: "group", messages: collabTranscript }),
    {
      wrapper: ({ children }) => core.wrap(children),
    }
  );
  await waitFor(() =>
    expect(result.current[0]).toMatchObject({
      conversationId: "cnv_collab",
      groupId: "grp_collab_iso",
      title: "Check weather",
    })
  );
  unmount();
});

it("docks workspace needs_review and escalated Station/Code tasks on Home without leaking non-review or other-workspace tasks", async () => {
  const stationReviewId = "station:gt1:42";
  const stationEscalatedId = "station:gt1:43";
  let currentList: ProductInboxListResult = {
    activeWorkspaceId: "wsp_home",
    source: "live-sync",
    items: [
      {
        id: stationReviewId,
        conversationId: stationReviewId,
        groupId: "group",
        kind: "agent_task",
        workspaceId: "wsp_home",
        workspaceName: "Home",
        source: "station.chat",
        status: "ready_for_review",
        title: "Optimize Code task modal repo loading",
        updatedAt: 100,
        archiveVersion: 100,
        unsupported: ["comma"],
      },
      {
        id: stationEscalatedId,
        conversationId: stationEscalatedId,
        groupId: "group",
        kind: "agent_task",
        workspaceId: "wsp_home",
        workspaceName: "Home",
        source: "station.chat",
        status: "escalated",
        title: "Need approval for schema cutover",
        updatedAt: 105,
        archiveVersion: 105,
        unsupported: ["comma"],
      },
      {
        id: "cnv_running_other",
        conversationId: "cnv_running_other",
        groupId: "group",
        kind: "agent_task",
        workspaceId: "wsp_home",
        workspaceName: "Home",
        source: "salix.conversation",
        status: "in_progress",
        title: "Background build",
        updatedAt: 110,
      },
      {
        id: "cnv_done_other",
        conversationId: "cnv_done_other",
        groupId: "group",
        kind: "agent_task",
        workspaceId: "wsp_home",
        workspaceName: "Home",
        source: "salix.conversation",
        status: "completed",
        title: "Finished cleanup",
        updatedAt: 115,
      },
    ],
  };
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "tasks" && topic.hosted === "1" ? currentList : undefined,
  });

  const { result, rerender, unmount } = renderHook(
    ({ enabled, workspaceId }: { enabled: boolean; workspaceId: string }) =>
      useChatCreatedTasks({
        groupId: "group",
        messages: [],
        workspaceReview: { enabled, workspaceId },
      }),
    {
      initialProps: { enabled: true, workspaceId: "wsp_home" },
      wrapper: ({ children }) => core.wrap(children),
    }
  );

  await waitFor(() => expect(result.current).toHaveLength(2));
  expect(result.current[0]).toMatchObject({
    conversationId: stationReviewId,
    statusBucket: "needs_review",
    needsInput: false,
    title: "Optimize Code task modal repo loading",
    archiveVersion: 100,
    version: 100,
    turnKey: undefined,
  });
  expect(result.current[1]).toMatchObject({
    conversationId: stationEscalatedId,
    statusBucket: "needs_review",
    needsInput: true,
    title: "Need approval for schema cutover",
    archiveVersion: 105,
    version: 105,
  });

  // Switching to another workspace before the core's list catches up leaks none.
  rerender({ enabled: true, workspaceId: "wsp_other" });
  expect(result.current).toEqual([]);

  // Returning and hiding Home holds the current list without dropping rows.
  rerender({ enabled: true, workspaceId: "wsp_home" });
  await waitFor(() => expect(result.current).toHaveLength(2));
  const beforeHide = result.current;
  rerender({ enabled: false, workspaceId: "wsp_home" });
  expect(result.current).toBe(beforeHide);

  // Re-enabling after the station task finishes removes it cleanly.
  currentList = { ...currentList, items: [currentList.items[1]!] };
  rerender({ enabled: true, workspaceId: "wsp_home" });
  act(() => core.emit("tasks", currentList));
  await waitFor(() => expect(result.current).toHaveLength(1));
  expect(result.current[0]?.conversationId).toBe(stationEscalatedId);
  unmount();
});

it("deduplicates transcript-created tasks against workspace review tasks and does not resurrect dismissed ones", async () => {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "tasks"
        ? list
        : topic.topic === "taskSummaries"
          ? { summaries: [summary] }
          : topic.topic === "marks"
            ? { marks: topic.kind === "panel_dismissed" ? { task: 1 } : {} }
            : undefined,
  });
  const { result, unmount } = renderHook(
    () =>
      useChatCreatedTasks({
        groupId: "group",
        messages,
        workspaceReview: { enabled: true, workspaceId: "workspace" },
      }),
    { wrapper: ({ children }) => core.wrap(children) }
  );

  // `task` was announced in `messages` and dismissed at version 1 (run_started_at 0 <= 1),
  // so it must not leak back through the workspace review projection.
  await waitFor(() => expect(result.current).toEqual([]));
  unmount();
});
