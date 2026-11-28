import type { Meta, StoryObj } from "@storybook/react-vite";
import { useCallback, useRef, useState } from "react";
import { expect, fn, userEvent, within } from "storybook/test";
import type { TaskSummaryViewModel } from "../task-workspace";
import { HomeTasks } from "./HomeTasks";

const storyTasks: TaskSummaryViewModel[] = [
  {
    activityStatus: "running",
    id: "task-summarize",
    statusBucket: "in_progress",
    title: "Summarizing recent OpenAI's update and create a HTML",
    updatedAt: 1_778_112_000,
    worker: "claude",
  },
  {
    activityStatus: "running",
    id: "task-ui-library",
    statusBucket: "in_progress",
    title: "Implement UI library to Comma repo",
    updatedAt: 1_778_025_600,
  },
  {
    activityStatus: "ready_for_review",
    id: "task-refraction",
    statusBucket: "needs_review",
    title: "Start on refraction UI library",
    updatedAt: 1_777_939_200,
  },
  {
    activityStatus: "ready_for_review",
    id: "task-review",
    statusBucket: "needs_review",
    title: "Review the launch checklist for the mobile beta",
    updatedAt: 1_777_852_800,
    worker: "codex",
  },
  {
    activityStatus: "idle",
    id: "task-loop",
    loopStanding: { kind: "scheduled", text: "Every day at 9:00 AM" },
    statusBucket: "loops",
    title: "Daily AI radar",
    updatedAt: 1_777_766_400,
  },
  {
    activityStatus: "done",
    id: "task-done",
    statusBucket: "done",
    title: "Collect design tokens for the marketing site refresh",
    updatedAt: 1_777_680_000,
  },
];

/** The board with controls that make a Task arrive or move on, to preview the motion. */
function HomeTasksPlayground({
  onOpenTask,
  tasks: initialTasks,
}: {
  onOpenTask: (task: TaskSummaryViewModel) => void;
  tasks: TaskSummaryViewModel[];
}) {
  const [tasks, setTasks] = useState(initialTasks);
  const nextId = useRef(0);
  const addTask = useCallback(() => {
    nextId.current += 1;
    setTasks((current) => [
      {
        activityStatus: "running",
        id: `task-new-${nextId.current}`,
        statusBucket: "in_progress",
        title: `New task ${nextId.current}`,
        updatedAt: 1_778_200_000 + nextId.current,
      },
      ...current,
    ]);
  }, []);
  const finishFirstRunning = useCallback(() => {
    setTasks((current) => {
      const index = current.findIndex((task) => task.statusBucket === "in_progress");
      if (index < 0) return current;
      const next = [...current];
      next[index] = {
        ...next[index]!,
        activityStatus: "ready_for_review",
        statusBucket: "needs_review",
      };
      return next;
    });
  }, []);
  return (
    <div className="flex h-[640px] w-[340px] flex-col gap-md">
      <div className="flex gap-sm text-xs">
        <button onClick={addTask} type="button">
          +1 task
        </button>
        <button onClick={finishFirstRunning} type="button">
          Finish a running task
        </button>
      </div>
      <HomeTasks onAddTask={addTask} onOpenTask={onOpenTask} tasks={tasks} />
    </div>
  );
}

const meta = {
  title: "App components/Home Tasks",
  component: HomeTasksPlayground,
  parameters: {
    layout: "centered",
    docs: {
      description: {
        component:
          "Comma home Task board: every group of the reader's Tasks at once — waiting for them, running, automated, recently done. A Task that changes status glides to its new group; while the pointer is over the board, cards hold their places.",
      },
    },
  },
  args: { onOpenTask: fn(), tasks: storyTasks },
} satisfies Meta<typeof HomeTasksPlayground>;

export default meta;
type Story = StoryObj<typeof meta>;

export const Default: Story = {
  play: async ({ args, canvasElement }) => {
    const canvas = within(canvasElement);
    await userEvent.click(canvas.getByRole("button", { name: storyTasks[2]!.title }));
    await expect(args.onOpenTask).toHaveBeenCalled();
  },
};

export const Empty: Story = {
  args: { tasks: [] },
};
