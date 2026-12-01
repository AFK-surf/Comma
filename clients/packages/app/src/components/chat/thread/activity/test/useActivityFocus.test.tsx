import { act, renderHook, waitFor } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import type { ChatParticipantStatus } from "@comma/core/chat";
import type { ReactNode } from "react";
import { describe, expect, it } from "vitest";
import { useActivityFocus, useTaskParticipantFeeds } from "../useActivityFocus";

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

    const { result, unmount } = renderHook(
      () =>
        useActivityFocus({
          enabled: true,
          groupId: "group",
          messages: [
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
          ],
          participantStatus: undefined,
        }),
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
