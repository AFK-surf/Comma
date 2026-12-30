import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock } from "@comma/ui/clock/virtual";
import { act, renderHook, waitFor } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { testEpoch } from "@comma/test-utils/test-clock";
import type { ChatMessage, ChatParticipantStatus } from "@comma/core/chat";
import type { ReactNode } from "react";
import { describe, expect, it } from "vitest";
import {
  type ChatCreatedTask,
  useChatCreatedTasks,
} from "../../../tasks/useChatCreatedTasks";
import type { ActivityFocusTask } from "../activityFocus";
import { useMediaGeneration } from "../chatMediaGeneration";
import {
  useActivityFocus,
  useDelegatedMediaGeneration,
  useTaskParticipantFeeds,
} from "../useActivityFocus";

const makeDelegatedTask = (
  statusBucket: ChatCreatedTask["statusBucket"],
  overrides: Partial<ChatCreatedTask> = {}
): ChatCreatedTask => ({
  archiveVersion: undefined,
  conversationId: "t-img",
  groupId: "group",
  imageGeneration: true,
  loopStop: undefined,
  messageId: "a-1",
  needsAttention: false,
  needsInput: false,
  requestTurnKey: "u-1",
  statusBucket,
  title: "Generate a cat image",
  turnKey: "u-1",
  version: 1,
  ...overrides,
});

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
          conversationKey: "home",
          createdTasks: [],
          enabled: true,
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

  it("keeps following a running delegated image task and never resurrects an expired handoff on a later Router turn", () => {
    const clock = createVirtualUiClock({ start: testEpoch });
    const uninstall = installUiClock(clock);
    const core = createScriptedCore();
    const { rerender, result, unmount } = renderHook(
      ({
        conversationKey,
        enabled,
        participantStatus,
        status,
      }: {
        conversationKey: string;
        enabled: boolean;
        participantStatus: ChatParticipantStatus | undefined;
        status: ChatCreatedTask["statusBucket"];
      }) =>
        useDelegatedMediaGeneration({
          activityFocus: undefined,
          conversationKey,
          createdTasks: [makeDelegatedTask(status)],
          enabled,
          participantStatus,
        }),
      {
        initialProps: {
          conversationKey: "home",
          enabled: true,
          participantStatus: undefined as ChatParticipantStatus | undefined,
          status: "in_progress" as ChatCreatedTask["statusBucket"],
        },
        wrapper: ({ children }: { children: ReactNode }) => core.wrap(children),
      }
    );
    expect(result.current.generators).toEqual({ image: ["task:t-img"] });

    // Temporarily pausing the surface (e.g. opening Settings) preserves `made`.
    rerender({
      conversationKey: "home",
      enabled: false,
      participantStatus: undefined,
      status: "in_progress",
    });
    rerender({
      conversationKey: "home",
      enabled: true,
      participantStatus: undefined,
      status: "needs_review",
    });
    expect([...result.current.handingOff]).toEqual(["image"]);
    expect(result.current.handingOffTasks).toEqual({ image: ["task:t-img"] });

    // After 15s grace expires, Router becoming active on an unrelated Turn 2 must NOT resurrect handoff.
    act(() => clock.advance(16_000));
    expect([...result.current.handingOff]).toEqual([]);
    rerender({
      conversationKey: "home",
      enabled: true,
      participantStatus: {
        conversationId: "home",
        participantId: "router",
        state: "active",
        status: "Thinking",
        updatedAt: 2,
        waiting: true,
      },
      status: "needs_review",
    });
    expect([...result.current.handingOff]).toEqual([]);

    // Switching conversationKey clears scoped state synchronously.
    rerender({
      conversationKey: "other-conv",
      enabled: true,
      participantStatus: undefined,
      status: "needs_review",
    });
    expect([...result.current.handingOff]).toEqual([]);
    unmount();
    uninstall();
  });

  it("preserves MediaRun across temporary enabled=false pause and suppresses cold-start zombie image placeholders", () => {
    const clock = createVirtualUiClock({ start: testEpoch });
    const uninstall = installUiClock(clock);
    const core = createScriptedCore();
    const { rerender, result, unmount } = renderHook(
      ({
        enabled,
        messages,
        status,
      }: {
        enabled: boolean;
        messages: readonly ChatMessage[];
        status: ChatCreatedTask["statusBucket"];
      }) => {
        const delegated = useDelegatedMediaGeneration({
          activityFocus: undefined,
          conversationKey: "home",
          createdTasks: [makeDelegatedTask(status)],
          enabled,
          messages,
          participantStatus: undefined,
        });
        return useMediaGeneration({
          activity: undefined,
          conversationKey: "home",
          delegated,
          enabled,
          messages,
          participantStatus: undefined,
          participantStatuses: undefined,
          streaming: false,
        });
      },
      {
        initialProps: {
          enabled: true,
          messages: [] as readonly ChatMessage[],
          status: "in_progress" as ChatCreatedTask["statusBucket"],
        },
        wrapper: ({ children }: { children: ReactNode }) => core.wrap(children),
      }
    );
    expect(result.current.awaited).toEqual(["image"]);

    // Enter needs_review handoff, then pause surface (e.g. open Settings) for 3s and resume.
    rerender({ enabled: true, messages: [], status: "needs_review" });
    expect(result.current.awaited).toEqual(["image"]);
    rerender({ enabled: false, messages: [], status: "needs_review" });
    act(() => clock.advance(3_000));
    rerender({ enabled: true, messages: [], status: "needs_review" });
    expect(result.current.awaited).toEqual(["image"]);

    // Cold-start on a historical in_progress imageGeneration task whose image already landed after its TaskCard.
    const landedHistory = [
      {
        attachments: [],
        createdAt: testEpoch,
        messageId: "a-1",
        refs: [],
        role: "assistant",
        text: "started",
      },
      {
        attachments: [
          {
            attachmentIndex: 0,
            blockType: "image",
            fileName: "cat.png",
            mimeType: "image/png",
          },
        ],
        createdAt: testEpoch + 1000,
        messageId: "a-2",
        refs: [],
        role: "assistant",
        text: "",
      },
    ] as unknown as ChatMessage[];
    const cold = renderHook(
      () =>
        useDelegatedMediaGeneration({
          activityFocus: undefined,
          conversationKey: "home-cold",
          createdTasks: [makeDelegatedTask("in_progress")],
          enabled: true,
          messages: landedHistory,
          participantStatus: undefined,
        }),
      { wrapper: ({ children }: { children: ReactNode }) => core.wrap(children) }
    );
    expect(cold.result.current.generators).toEqual({});
    cold.unmount();
    unmount();
    uninstall();
  });
});
