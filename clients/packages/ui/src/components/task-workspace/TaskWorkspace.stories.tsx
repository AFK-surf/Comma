import type { Meta, StoryObj } from "@storybook/react-vite";
import { useRef, useState, type ReactNode } from "react";
import { fn } from "storybook/test";
import { ResizeContainer } from "../../dev";
import type { TaskStatusBucket } from "../task-workspace";
import { CalendarEditIcon, CalendarIcon, CalendarRepeatIcon } from "../icons";
import {
  TaskWorkspace,
  type TaskFilterSection,
  type TaskWorkspaceProps,
  type TaskWorkspaceTask,
} from ".";

const storyTasks: TaskWorkspaceTask[] = [
  {
    activityStatus: "ready_for_review",
    conversationId: "conversation-feedback",
    groupId: "group-comma",
    updatedAt: 1_777_939_200,
    id: "task-feedback",
    messages: [],
    statusBucket: "needs_review",
    title: "Summarize the latest product feedback into themes",
    worker: "codex",
    workspaceId: "workspace-comma",
  },
  {
    activityStatus: "running_tests",
    conversationId: "conversation-progress",
    groupId: "group-comma",
    updatedAt: 1_778_025_600,
    id: "task-progress",
    lastMessage: {
      content: "I am checking the source references and running the final tests.",
      id: "progress-message",
      role: "assistant",
      roleLabel: "Comma",
    },
    messages: [
      {
        content: "Create an implementation-ready brief for the new onboarding flow.",
        id: "progress-user-message",
        role: "user",
        roleLabel: "You",
      },
      {
        content:
          "I have grouped the findings and am checking the source references now.",
        id: "progress-assistant-message",
        role: "assistant",
        roleLabel: "Comma",
      },
    ],
    statusBucket: "in_progress",
    title: "Prepare the onboarding implementation brief",
    worker: "claude",
    workspaceId: "workspace-comma",
  },
  {
    activityStatus: "ready_for_review",
    conversationId: "conversation-review",
    groupId: "group-comma",
    updatedAt: 1_778_112_000,
    id: "task-review",
    messages: [
      {
        content: "The launch checklist is ready for your review.",
        id: "review-message",
        role: "assistant",
        roleLabel: "Comma",
      },
    ],
    statusBucket: "needs_review",
    title: "Review the desktop launch checklist",
    worker: "codex",
    workspaceId: "workspace-comma",
  },
  {
    activityStatus: "completed",
    conversationId: "conversation-done",
    groupId: "group-comma",
    updatedAt: 1_777_852_800,
    id: "task-done",
    messages: [],
    statusBucket: "done",
    title: "Publish the weekly customer insight digest",
    worker: "claude",
    workspaceId: "workspace-comma",
  },
  {
    activityStatus: "failed",
    conversationId: "conversation-cancelled",
    groupId: "group-comma",
    updatedAt: 1_777_766_400,
    id: "task-cancelled",
    messages: [],
    statusBucket: "cancelled",
    title: "Archive the superseded research workspace",
    worker: "codex",
    workspaceId: "workspace-comma",
  },
];

const meta = {
  title: "App components/Tasks/Task Workspace",
  component: TaskWorkspace,
  args: {
    onChatWithComma: fn(),
    onCopyLink: fn(),
    onCreateTask: fn(),
    onExpand: fn(),
    onRetry: fn(),
    onSendMessage: fn(async () => undefined),
    tasks: storyTasks,
    userEmail: "alex@comma.app",
    workerFilterOptions: ["codex", "claude"],
  },
  parameters: {
    layout: "fullscreen",
  },
  render: (args, { globals }) => (
    <TaskWorkspaceFrame {...args} isDark={globals.theme === "dark"} />
  ),
} satisfies Meta<typeof TaskWorkspace>;

export default meta;
type Story = StoryObj<typeof meta>;

function TaskWorkspaceFrame(args: TaskWorkspaceProps) {
  return (
    <ResizeContainer
      centered
      defaultCenterMode
      defaultMode="relative"
      defaultRect={{ width: 1440, height: 860 }}
      defaultResizable
      minHeight={480}
      minWidth={720}
    >
      <div className="absolute inset-0 overflow-hidden rounded-xl border border-primary bg-main-panel-bg shadow-lg">
        <TaskWorkspace {...args} />
      </div>
    </ResizeContainer>
  );
}

export const Complete: Story = {
  name: "Complete workspace",
};

const dateOptions = [
  { id: "all", label: "All tasks", count: 315 },
  { id: "1d", label: "1 day ago", count: 0 },
  { id: "3d", label: "3 days ago", count: 0 },
  { id: "1w", label: "1 week ago", count: 3 },
  { id: "1m", label: "1 month ago", count: 10 },
  { id: "3m", label: "3 months ago", count: 155 },
  { id: "6m", label: "6 months ago", count: 315 },
  { id: "1y", label: "1 year ago", count: 315 },
];
const dateSection = (
  id: string,
  label: string,
  icon: ReactNode
): TaskFilterSection => ({
  icon,
  id,
  label,
  narrowed: false,
  onChange: fn(),
  options: dateOptions,
  selected: new Set(["all"]),
  selectionMode: "single",
});

/** A group of sections opens one level further: Dates, then each date's windows. */
export const DateFilter: Story = {
  args: {
    filterSections: [
      {
        icon: <CalendarIcon />,
        id: "dates",
        label: "Dates",
        sections: [
          dateSection("date:created", "Created date", <CalendarEditIcon />),
          dateSection("date:updated", "Updated date", <CalendarRepeatIcon />),
        ],
      },
    ],
  },
  name: "Date filter",
};

export const Empty: Story = {
  args: {
    tasks: [],
  },
  name: "Empty workspace",
};

export const ListView: Story = {
  args: {
    initialView: "list",
  },
  name: "List view",
};

export const SelectedTask: Story = {
  args: {
    initialTaskId: "task-progress",
  },
  name: "Selected task",
};

export const Loading: Story = {
  args: {
    loading: true,
    tasks: [],
  },
  name: "Loading",
};

export const ErrorState: Story = {
  args: {
    loadError: "fixture-load-error",
    onRetry: fn(),
    tasks: [],
  },
  name: "Load error",
};

/**
 * The persisted-order contract: drops report through `onTaskOrderChange`, the
 * arrangement is fed back through `taskOrder`, and a remount (a reload, in
 * app terms) restores it. The "store" here is a ref that outlives the
 * workspace instance, standing in for the Group-stored order on the server.
 */
function PersistedOrderPlayground(args: TaskWorkspaceProps) {
  const storeRef = useRef<Partial<Record<TaskStatusBucket, readonly string[]>>>({});
  const [epoch, setEpoch] = useState(0);
  const [, forceRender] = useState(0);

  return (
    <div className="flex h-[720px] flex-col gap-md p-md">
      <button
        className="self-start rounded-md border border-primary px-lg py-xs text-sm"
        data-testid="persisted-order-reload"
        onClick={() => setEpoch((current) => current + 1)}
        type="button"
      >
        Reload workspace
      </button>
      <div className="relative min-h-0 flex-1 overflow-hidden rounded-xl border border-primary bg-main-panel-bg">
        <TaskWorkspace
          {...args}
          key={epoch}
          onTaskOrderChange={(bucket, ids) => {
            storeRef.current = { ...storeRef.current, [bucket]: ids };
            forceRender((current) => current + 1);
          }}
          taskOrder={storeRef.current}
        />
      </div>
    </div>
  );
}

export const PersistedOrder: Story = {
  name: "Persisted order",
  args: {
    initialView: "board",
    // The Needs Review column holds exactly the two cards the order spec drags.
    tasks: [
      ...storyTasks.filter((task) => task.id !== "task-review"),
      {
        activityStatus: "ready_for_review",
        conversationId: "conversation-design-tokens",
        groupId: "group-comma",
        updatedAt: 1_777_852_800,
        id: "task-design-tokens",
        messages: [],
        statusBucket: "needs_review",
        title: "Collect design tokens for the marketing refresh",
        worker: "claude",
        workspaceId: "workspace-comma",
      },
    ],
  },
  render: (args) => <PersistedOrderPlayground {...args} />,
};
