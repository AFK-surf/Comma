import { act, render, screen } from "@comma/test-utils/render";
import { describe, expect, it } from "vitest";
import { InlineTask } from "../../inline-task";
import { TaskProgressContext, type TaskProgressSource } from "../taskProgress";
import { TaskSummaryCard, type TaskSummaryViewModel } from "../TaskSummaryCard";
import type { TaskStatusBucket } from "../taskStatus";

const RESTING_BUCKETS: TaskStatusBucket[] = ["needs_review", "done", "cancelled"];

function task(
  statusBucket: TaskStatusBucket,
  overrides: Partial<TaskSummaryViewModel> = {}
): TaskSummaryViewModel {
  return {
    activityStatus: statusBucket === "in_progress" ? "working" : "idle",
    id: `task-${statusBucket}`,
    statusBucket,
    title: "Generate the quarterly launch brief",
    updatedAt: Date.UTC(2026, 7, 13),
    ...overrides,
  };
}

const metaRow = (root: HTMLElement) =>
  root.querySelector('[data-slot="task-card-meta-row"]');

it("shows a meeting waiting for recording without claiming the Worker is running", () => {
  render(
    <TaskSummaryCard
      task={task("in_progress", { activityStatus: "meeting_awaiting_recording" })}
    />
  );
  expect(screen.getByText("Waiting for recording")).toBeInTheDocument();
});

const spinning = (root: HTMLElement) =>
  root.querySelector("svg.comma-task-status-spin");

describe("Task status glyph", () => {
  it("pauses, and says why, while the Task's Loop is paused", () => {
    const { container } = render(
      <TaskSummaryCard
        task={task("loops", {
          loopStop: { text: "Paused · usage limit reached", failed: false },
        })}
      />
    );
    expect(spinning(container)).toBeNull();
    expect(container.querySelector("svg.comma-task-status-paused")).toBeTruthy();
    expect(screen.getByText("Paused · usage limit reached")).toBeInTheDocument();
    expect(container.querySelector(".comma-shiny-text")).toBeNull();
  });

  it("shows the error glyph once the Task's Loop stopped on an error", () => {
    const { container } = render(
      <TaskSummaryCard
        task={task("loops", {
          loopStop: { text: "Stopped · couldn’t reach this task", failed: true },
        })}
      />
    );
    expect(spinning(container)).toBeNull();
    expect(container.querySelector("svg.comma-task-status-loop-failed")).toBeTruthy();
    expect(screen.getByText("Stopped · couldn’t reach this task")).toBeInTheDocument();
  });

  it("shows a static scheduled glyph, cadence, and next run while an active scheduled Loop waits", () => {
    const { container } = render(
      <TaskSummaryCard
        task={task("loops", {
          loopStanding: {
            kind: "scheduled",
            text: "Every day at 9:00 AM",
            title: "Every day at 9:00 AM · China Standard Time",
            nextRunText: "Next run Nov 22, 9:00 AM",
          },
        })}
      />
    );
    expect(spinning(container)).toBeNull();
    expect(container.querySelector("svg.comma-task-status-loop-standing")).toBeTruthy();
    expect(container.querySelector(".comma-shiny-text")).toBeNull();
    expect(screen.getByText("Every day at 9:00 AM")).toHaveAttribute(
      "title",
      "Every day at 9:00 AM · China Standard Time"
    );
    expect(container.querySelector('[data-slot="task-card-footer"]')).toHaveTextContent(
      "Next run Nov 22, 9:00 AM"
    );
  });
});

describe("Task card progress line", () => {
  it("prefers the last message over the activity label", () => {
    const { container } = render(
      <TaskSummaryCard
        task={task("in_progress", {
          lastMessage: {
            content: "I am checking it now.",
            id: "msg_1",
            role: "assistant",
            roleLabel: "Comma",
          },
        })}
      />
    );

    expect(container.querySelector(".comma-shiny-text")).toHaveTextContent(
      "I am checking it now."
    );
  });

  it.each(RESTING_BUCKETS)("drops the row entirely for %s", (statusBucket) => {
    const { container } = render(<TaskSummaryCard task={task(statusBucket)} />);

    expect(metaRow(container)).toBeNull();
    expect(container.querySelector(".comma-shiny-text")).toBeNull();
  });

  it("keeps a resting task's row gone even when it reports an activity", () => {
    // Needs-review tasks report a "waiting for review" activity; that is a
    // state, not progress, and the status icon already says it.
    const { container } = render(
      <TaskSummaryCard
        task={task("needs_review", { activityStatus: "waiting_for_review" })}
      />
    );

    expect(metaRow(container)).toBeNull();
    expect(screen.queryByText("Needs Review")).toBeNull();
  });

  it("keeps the line on a running task whose activity has gone idle", () => {
    // Idle activity still means running; dropping the line here made a live
    // task look inert on the Comma assistant surface.
    const { container } = render(
      <TaskSummaryCard task={task("in_progress", { activityStatus: "idle" })} />
    );

    expect(metaRow(container)).toBeTruthy();
    expect(container.querySelector(".comma-shiny-text")).toHaveTextContent(
      "In progress"
    );
  });
});

function source(initial: Record<string, string>) {
  let steps = new Map(Object.entries(initial));
  const listeners = new Set<() => void>();
  const value: TaskProgressSource = {
    subscribe(listener) {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
    progressOf: (taskId) => steps.get(taskId),
  };
  const publish = (next: Record<string, string>) => {
    steps = new Map(Object.entries(next));
    for (const listener of listeners) listener();
  };
  return { publish, value };
}

describe("Task card live progress", () => {
  it("shows its followed Worker's step in place of the stale status words", () => {
    const steps = source({ "task-a": "Read SKILL.md" });
    const { container } = render(
      <TaskProgressContext.Provider value={steps.value}>
        <TaskSummaryCard task={task("in_progress", { id: "task-a" })} />
        <TaskSummaryCard task={task("in_progress", { id: "task-b" })} />
      </TaskProgressContext.Provider>
    );
    const lines = () =>
      [...container.querySelectorAll(".comma-shiny-text")].map(
        (line) => line.textContent
      );

    expect(lines()).toEqual(["Read SKILL.md", "Working"]);
    act(() => steps.publish({ "task-a": "Ran the tests", "task-b": "Thinking" }));
    expect(lines()).toEqual(["Ran the tests", "Thinking"]);
  });

  it("keeps a resting Task's row gone though a step is still known", () => {
    const steps = source({ "task-done": "Ran the tests" });
    const { container } = render(
      <TaskProgressContext.Provider value={steps.value}>
        <TaskSummaryCard task={task("done", { id: "task-done" })} />
      </TaskProgressContext.Provider>
    );

    expect(metaRow(container)).toBeNull();
  });
});

describe("Inline Task hover card", () => {
  const link = <a aria-label="Open Generate the quarterly launch brief" href="#task" />;

  it("shows progress on a running task whose preview has not loaded yet", () => {
    const { baseElement } = render(
      <InlineTask
        defaultOpen
        link={link}
        task={task("in_progress", { activityStatus: "idle" })}
      />
    );

    expect(baseElement.querySelector(".comma-shiny-text")).toHaveTextContent(
      "In progress"
    );
  });

  it("shows no line for a resting task", () => {
    const { baseElement } = render(
      <InlineTask
        defaultOpen
        link={link}
        task={task("needs_review", { activityStatus: "waiting_for_review" })}
      />
    );

    expect(baseElement.querySelector('[data-slot="task-card-meta-row"]')).toBeNull();
  });
});
