import type { NotchHostEvent } from "@comma/native-bridge";
import { cleanup, render } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { ActivityFocusWorker } from "../../chat/thread/activity/activityFocus";
import type { WorkerStepsView } from "../../chat/thread/activity/useWorkerSteps";
import { NotchTaskSync } from "../NotchTaskSync";
import { TaskSteps, TaskStepsContext } from "../taskSteps";
import type { TaskViewModel } from "../useWorkspaceTasks";

const mockUpdate = vi.fn().mockResolvedValue({ type: "ack" });
const mockClose = vi.fn().mockResolvedValue({ type: "ack" });
const mockHide = vi.fn().mockResolvedValue({ type: "ack" });
const mockFocus = vi.fn().mockResolvedValue(undefined);
const mockNavigate = vi.fn().mockResolvedValue(undefined);
const mockSelectWorkspace = vi.fn();
const mockUseWorkerSteps = vi.fn<() => WorkerStepsView>();

let mockTasks: TaskViewModel[] = [];
let mockWorkers = new Map<string, ActivityFocusWorker | null>();
let mockStepsView: WorkerStepsView = {
  clock: new Intl.DateTimeFormat("en-US", {
    hour: "2-digit",
    minute: "2-digit",
    hourCycle: "h23",
  }),
  progress: undefined,
  shown: undefined,
  working: false,
};

vi.mock("@comma/i18n/react", () => ({
  useCommaMessages: () => ({
    inbox_open_chat: () => "Open chat",
    notch_task_dismiss: () => "Dismiss",
    notch_tasks_subtitle: () => "Running tasks",
    notch_tasks_title: () => "Tasks",
    tasks_in_progress: () => "In progress",
    workspace_personal_label: () => "Personal",
  }),
}));

vi.mock("@comma/native-bridge", () => ({
  getNativeBridge: () => ({
    notch: {
      close: mockClose,
      hide: mockHide,
      onEvent: (_listener: (event: NotchHostEvent) => void) => () => undefined,
      update: mockUpdate,
    },
    platform: "electron",
    windows: {
      focus: mockFocus,
    },
  }),
}));

vi.mock("@tanstack/react-router", () => ({
  useNavigate: () => mockNavigate,
}));

vi.mock("../../chat/ChatProvider", () => ({
  useChatProductLease: () => ({ accountKey: "acct-1" }),
}));

vi.mock("../../activeWorkspace", () => ({
  useActiveWorkspaceId: () => "ws_1",
  useSelectWorkspace: () => mockSelectWorkspace,
  useWorkspaces: () => undefined,
}));

vi.mock("../useWorkspaceTasks", () => ({
  useWorkspaceTasks: () => ({ tasks: mockTasks }),
}));

vi.mock("../../chat/thread/activity/useActivityFocus", () => ({
  useTaskParticipantFeeds: (_groupId: string, ids: readonly string[]) => {
    const result = new Map<string, ActivityFocusWorker | null>();
    for (const id of ids) {
      if (mockWorkers.has(id)) result.set(id, mockWorkers.get(id)!);
    }
    return result;
  },
}));

vi.mock("../../chat/thread/activity/useWorkerSteps", () => ({
  useWorkerSteps: () => mockUseWorkerSteps(),
}));

function makeCollabTask(id: string, title: string, updatedAt = 100): TaskViewModel {
  return {
    activityStatus: "active",
    conversationId: `cnv_${id}`,
    groupId: `grp_collab_${id}`,
    id,
    messages: [],
    origin: undefined,
    statusBucket: "in_progress",
    title,
    together: ["usr_host", "usr_peer"],
    updatedAt,
    workspaceId: "ws_1",
  };
}

describe("NotchTaskSync collaborative tasks", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockTasks = [];
    mockWorkers = new Map();
    mockStepsView = {
      ...mockStepsView,
      shown: undefined,
      working: false,
    };
    mockUseWorkerSteps.mockImplementation(() => mockStepsView);
  });

  afterEach(() => {
    cleanup();
  });

  it("never lists a Collaborative Task in the Notch, while publishing Task card steps only while its Worker runs", () => {
    const taskSteps = new TaskSteps();
    const collab = makeCollabTask("collab-1", "Check today's weather");
    mockTasks = [collab];
    mockWorkers = new Map([
      [
        collab.conversationId,
        {
          active: false,
          avatarId: "agt_1",
          failed: false,
          name: "Comma",
          participantId: "prt_1",
        },
      ],
    ]);

    const { rerender } = render(
      <TaskStepsContext.Provider value={taskSteps}>
        <NotchTaskSync />
      </TaskStepsContext.Provider>
    );

    expect(mockUpdate).toHaveBeenCalled();
    expect(mockUpdate.mock.lastCall?.[0]).toMatchObject({
      hasActivity: false,
      tasks: [],
    });
    expect(taskSteps.progressOf(collab.id)).toBeUndefined();
    expect(mockUseWorkerSteps).not.toHaveBeenCalled();

    // Worker starts running: Notch still excludes it, while Task cards receive its live step.
    mockWorkers = new Map([
      [
        collab.conversationId,
        {
          active: true,
          avatarId: "agt_1",
          failed: false,
          name: "Comma",
          participantId: "prt_1",
        },
      ],
    ]);
    mockStepsView = {
      ...mockStepsView,
      shown: { at: 100, words: "Checking forecast" },
      working: true,
    };
    rerender(
      <TaskStepsContext.Provider value={taskSteps}>
        <NotchTaskSync />
      </TaskStepsContext.Provider>
    );

    expect(mockUpdate.mock.lastCall?.[0]).toMatchObject({
      hasActivity: false,
      tasks: [],
    });
    expect(mockUseWorkerSteps).toHaveBeenCalled();
    expect(taskSteps.progressOf(collab.id)).toBe("Checking forecast");

    // Worker finishes while the Collaborative Task stays active: Task card step clears immediately.
    mockWorkers = new Map([
      [
        collab.conversationId,
        {
          active: false,
          avatarId: "agt_1",
          failed: false,
          name: "Comma",
          participantId: "prt_1",
        },
      ],
    ]);
    mockStepsView = {
      ...mockStepsView,
      shown: { at: 100, words: "Checking forecast" },
      working: false,
    };
    rerender(
      <TaskStepsContext.Provider value={taskSteps}>
        <NotchTaskSync />
      </TaskStepsContext.Provider>
    );

    expect(mockUpdate.mock.lastCall?.[0]).toMatchObject({
      hasActivity: false,
      tasks: [],
    });
    expect(taskSteps.progressOf(collab.id)).toBeUndefined();
  });

  it("keeps plain running tasks in the Notch alongside active Collaborative Tasks", () => {
    const plain: TaskViewModel = {
      activityStatus: "active",
      conversationId: "cnv_plain",
      groupId: "grp_1",
      id: "plain-1",
      messages: [],
      origin: undefined,
      statusBucket: "in_progress",
      title: "Plain task",
      updatedAt: 50,
      workspaceId: "ws_1",
    };
    const collab = makeCollabTask("collab-2", "Shared weather check", 100);
    mockTasks = [plain, collab];
    mockWorkers = new Map([
      [
        collab.conversationId,
        {
          active: true,
          avatarId: "agt_1",
          failed: false,
          name: "Comma",
          participantId: "prt_1",
        },
      ],
    ]);

    render(<NotchTaskSync />);

    expect(mockUpdate.mock.lastCall?.[0]).toMatchObject({
      hasActivity: true,
      tasks: [{ id: "plain-1", title: "Plain task" }],
    });
  });
});
