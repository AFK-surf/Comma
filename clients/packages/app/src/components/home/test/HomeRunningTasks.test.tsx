import { CommaI18nProvider } from "@comma/i18n/react";
import { fireEvent, render, screen, within } from "@comma/test-utils/render";
import { testEpoch } from "@comma/test-utils/test-clock";
import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock } from "@comma/ui/clock/virtual";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { TaskViewModel } from "../../tasks/useWorkspaceTasks";
import { HomeRunningTasks } from "../HomeRunningTasks";

let restoreClock: () => void;

beforeEach(() => {
  restoreClock = installUiClock(createVirtualUiClock({ start: testEpoch }));
});

afterEach(() => {
  restoreClock();
});

function makeTask(id: string, title: string, minutesAgo = 5): TaskViewModel {
  const startedAt = testEpoch - minutesAgo * 60_000;
  return {
    activityStatus: "running",
    conversationId: id,
    createdAt: startedAt,
    groupId: "grp-1",
    id,
    messages: [],
    origin: undefined,
    runStartedAt: startedAt,
    statusBucket: "in_progress",
    title,
    updatedAt: startedAt,
    workspaceId: "wsp-1",
  };
}

describe("HomeRunningTasks", () => {
  it("renders each running task in its own card below the section heading", () => {
    const first = makeTask("t-1", "Draft release notes", 4);
    const second = makeTask("t-2", "Book the venue", 12);
    const onOpenTask = vi.fn();

    render(
      <CommaI18nProvider locale="en">
        <HomeRunningTasks onOpenTask={onOpenTask} running={[first, second]} />
      </CommaI18nProvider>
    );

    const section = screen.getByTestId("fp-daily-todos");
    const heading = within(section).getByRole("heading", { name: "In progress" });
    expect(heading.closest("li")).toBeNull();

    const cards = within(section).getAllByRole("listitem");
    expect(cards).toHaveLength(2);
    expect(within(cards[0]!).getAllByTestId("fp-daily-todo-row")).toHaveLength(1);
    expect(within(cards[1]!).getAllByTestId("fp-daily-todo-row")).toHaveLength(1);
    expect(cards[0]).toHaveTextContent("Draft release notes");
    expect(cards[1]).toHaveTextContent("Book the venue");

    const icons = section.querySelectorAll("svg");
    expect(icons).toHaveLength(2);
    for (const icon of icons) {
      expect(icon.getAttribute("style")).toBeNull();
    }

    fireEvent.click(within(cards[1]!).getByTestId("fp-daily-todo-row"));
    expect(onOpenTask).toHaveBeenCalledWith(second);
  });

  it("shows overflow count and intercepts space context menu", () => {
    const tasks = [
      makeTask("t-1", "Task 1"),
      makeTask("t-2", "Task 2"),
      makeTask("t-3", "Task 3"),
      makeTask("t-4", "Task 4"),
    ];
    const onOpenAll = vi.fn();
    const parentContextMenu = vi.fn();

    render(
      <CommaI18nProvider locale="en">
        <div onContextMenu={parentContextMenu}>
          <HomeRunningTasks onOpenAll={onOpenAll} running={tasks} />
        </div>
      </CommaI18nProvider>
    );

    const section = screen.getByTestId("fp-daily-todos");
    expect(within(section).getAllByRole("listitem")).toHaveLength(3);

    const more = within(section).getByTestId("fp-daily-todo-more");
    expect(more).toHaveTextContent("1 more");
    fireEvent.click(more);
    expect(onOpenAll).toHaveBeenCalledTimes(1);

    const event = new MouseEvent("contextmenu", { bubbles: true, cancelable: true });
    section.dispatchEvent(event);
    expect(event.defaultPrevented).toBe(true);
    expect(parentContextMenu).not.toHaveBeenCalled();
  });
});
