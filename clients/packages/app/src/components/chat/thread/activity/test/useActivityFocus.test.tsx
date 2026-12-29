import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock } from "@comma/ui/clock/virtual";
import { act, renderHook, waitFor } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { testEpoch } from "@comma/test-utils/test-clock";
import type { ChatMessage, ChatParticipantStatus } from "@comma/core/chat";
import type { ReactNode } from "react";
import { describe, expect, it } from "vitest";
import { useChatCreatedTasks } from "../../../tasks/useChatCreatedTasks";
import type { ActivityFocusTask } from "../activityFocus";
import {
  useActivityFocus,
  useDelegatedMediaGeneration,
  useTaskParticipantFeeds,
} from "../useActivityFocus";

// How often the core reads each feed, and what it keeps through reconnects, is tested in
// packages/core/test/task-workers.test.ts.

const worker = {
  active: true,
  avatarId: "actor_worker",
  name: "Codex Worker",
  participantId: "ptp_worker",
};

describe("useTaskParticipantFeeds", () => {
  it("asks the core to follow at most two Tasks, shows each bound Worker, and lets go on unmount", async () => {
    let value: Record<string, unknown> = {};
    const shown: Record<string, unknown>[] = [];
    const left: Record<string, unknown>[] = [];
    const core = createScriptedCore({
      values: (topic) => (topic.topic === "taskWorkers" ? value : undefined),
      onSubscribe: (topic) => shown.push(topic),
      onUnsubscribe: (topic) => left.push(topic),
    });
    const { result, unmount } = renderHook(
      () => useTaskParticipantFeeds("group", ["t1", "t2", "t3", "t4", "t5"]),
      { wrapper: ({ children }: { children: ReactNode }) => core.wrap(children) }
    );
    await waitFor(() =>
      expect(shown).toEqual([{ topic: "taskWorkers", group: "group", ids: "t1,t2" }])
    );
    expect(result.current.size).toBe(0);

    act(() => {
      value = { t1: null, t2: worker };
      core.changed("taskWorkers");
    });
    await waitFor(() => expect(result.current.get("t2")).toEqual(worker));
    // A Task with no bound Worker yet is a known answer.
    expect(result.current.get("t1")).toBeNull();

    unmount();
    await waitFor(() => expect(left).toHaveLength(1));
  });
});

const summary = (id: string, status: string) => ({
  id,
  group_id: "group",
  kind: "agent_task" as const,
  status,
  title: id,
});

describe("useActivityFocus", () => {
  it("never follows or opens a feed for a Task that ended", async () => {
    const shown: Record<string, unknown>[] = [];
    const core = createScriptedCore({
      values: (topic) =>
        topic.topic === "taskSummaries"
          ? {
              summaries: [
                summary("t_failed", "failed"),
                summary("t_run1", "active"),
                summary("t_done", "completed"),
                summary("t_run2", "active"),
              ],
            }
          : topic.topic === "taskWorkers"
            ? { t_run1: worker, t_run2: null }
            : undefined,
      onSubscribe: (topic) => shown.push(topic),
    });
    const participantStatus: ChatParticipantStatus = {
      conversationId: "home",
      participantId: "router",
      state: "active",
      status: "is thinking...",
      updatedAt: 1,
      workingConversationIds: ["t_failed", "t_run1", "t_done", "t_run2"],
    };
    const { result, unmount } = renderHook(
      () =>
        useActivityFocus({
          createdTasks: [],
          enabled: true,
          groupId: "group",
          messages: [],
          participantStatus,
        }),
      { wrapper: ({ children }: { children: ReactNode }) => core.wrap(children) }
    );
    await waitFor(() =>
      expect(result.current?.tasks.map((task) => task.conversationId)).toEqual([
        "t_run1",
        "t_run2",
      ])
    );
    expect(result.current).toMatchObject({
      mode: "following",
      tasks: [{ worker }, { worker: null }],
    });
    expect(shown.filter((topic) => topic.topic === "taskWorkers")).toEqual([
      { topic: "taskWorkers", group: "group", ids: "t_run1,t_run2" },
    ]);
    unmount();
  });

  it("subscribes taskWorkers to an isolated collaborative task's own groupId instead of Home", async () => {
    const shown: Record<string, unknown>[] = [];
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "tasks") {
          return {
            items: [
              {
                conversationId: "cnv_collab",
                groupId: "grp_collab_iso",
                kind: "agent_task",
                status: "active",
                statusBucket: "in_progress",
                title: "Shared weather check",
                together: [{ id: "usr_a", name: "User A", status: "invited" }],
                updatedAt: 20,
                workspaceId: "wsp_1",
              },
            ],
            workspaces: [{ id: "wsp_1", group_id: "group", name: "Personal" }],
          };
        }
        if (topic.topic === "taskSummaries") {
          return { summaries: [] };
        }
        if (topic.topic === "taskWorkers" && topic.group === "grp_collab_iso") {
          return { cnv_collab: worker };
        }
        return undefined;
      },
      onSubscribe: (topic) => shown.push(topic),
    });

    const messages: ChatMessage[] = [
      {
        createdAt: 10,
        createdTasks: [
          {
            conversationId: "cnv_collab",
            groupId: "grp_collab_iso",
            title: "Shared weather check",
          },
        ],
        messageId: "msg_1",
        role: "assistant",
        text: "Started collaboration",
      } as never,
    ];
    const { result, unmount } = renderHook(
      () => {
        const createdTasks = useChatCreatedTasks({ groupId: "group", messages });
        return useActivityFocus({
          createdTasks,
          enabled: true,
          groupId: "group",
          messages,
          participantStatus: undefined,
        });
      },
      { wrapper: ({ children }: { children: ReactNode }) => core.wrap(children) }
    );

    await waitFor(() =>
      expect(result.current?.tasks).toEqual([
        expect.objectContaining({
          conversationId: "cnv_collab",
          groupId: "grp_collab_iso",
          worker,
        }),
      ])
    );
    expect(shown.filter((topic) => topic.topic === "taskWorkers")).toEqual([
      { topic: "taskWorkers", group: "grp_collab_iso", ids: "cnv_collab" },
    ]);
    unmount();
  });
});

describe("useDelegatedMediaGeneration", () => {
  type Step = {
    /** The tool the Task's Worker runs, if any. */
    tool?: string;
    status?: ActivityFocusTask["statusBucket"];
    imageGeneration?: boolean;
  };

  /** One conversation whose Tasks (t1, t2, ...) are each at a step. */
  function follow(...first: Step[]) {
    const clock = createVirtualUiClock({ start: testEpoch });
    const uninstall = installUiClock(clock);
    const core = createScriptedCore();
    const taskOf = (
      { tool, status = "in_progress", imageGeneration }: Step,
      index: number
    ) => ({
      conversationId: `t${index + 1}`,
      groupId: "group",
      imageGeneration,
      statusBucket: status,
      worker: { ...worker, active: tool !== undefined, toolName: tool },
    });
    const { rerender, result, unmount } = renderHook(
      ({ steps }: { steps: Step[] }) =>
        useDelegatedMediaGeneration({
          activityFocus: {
            groupId: "group",
            mode: "following",
            tasks: steps.map(taskOf),
          },
          createdTasks: [],
          enabled: true,
          groupId: "group",
          messages: [],
          participantStatus: undefined,
        }),
      {
        initialProps: { steps: first },
        wrapper: ({ children }: { children: ReactNode }) => core.wrap(children),
      }
    );
    return {
      get making() {
        return result.current.generators;
      },
      get handing() {
        return [...result.current.handingOff];
      },
      after: (ms: number) => act(() => clock.advance(ms)),
      tell: (...steps: Step[]) => rerender({ steps }),
      end: () => {
        unmount();
        uninstall();
      },
    };
  }

  it("says what a Task's Worker makes, and a Task made for an image before its tool runs", () => {
    const chat = follow({ tool: "video.generate" });
    expect(chat.making).toEqual({ video: ["task:t1"] });
    chat.tell({ imageGeneration: true, tool: "audio.generate" });
    expect(chat.making).toEqual({ audio: ["task:t1"], image: ["task:t1"] });
    chat.end();
  });

  it("waits for the Router to deliver what a Task made, for a while", () => {
    const chat = follow({ tool: "video.generate" });
    chat.tell({ tool: "exec_command" });
    expect(chat.making).toEqual({});
    chat.after(20_000);
    expect(chat.handing).toEqual(["video"]);
    chat.tell({ status: "needs_review" });
    chat.after(14_000);
    expect(chat.handing).toEqual(["video"]);
    chat.after(2_000);
    expect(chat.handing).toEqual([]);
    chat.end();
  });

  it("gives a Task still at work its time, whatever the one named after it waits for", () => {
    const chat = follow({ tool: "video.generate" }, { tool: "audio.generate" });
    chat.tell({ tool: "exec_command" }, { status: "needs_review" });
    chat.after(20_000);
    expect(chat.handing).toContain("video");
    chat.end();
  });

  it("waits for nothing a Task was not seen making, or made and then dropped", () => {
    const chat = follow({ tool: "exec_command" });
    chat.tell({ status: "needs_review" });
    expect(chat.handing).toEqual([]);
    chat.tell({ tool: "audio.generate" });
    chat.tell({ status: "cancelled" });
    expect(chat.handing).toEqual([]);
    chat.end();
  });
});
