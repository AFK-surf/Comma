import "@comma/ui/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import { useState } from "react";
import { afterEach, describe, expect, it } from "vitest";
import { page, userEvent } from "vitest/browser";
import {
  TaskBoard,
  TaskBoardColumn,
  TaskCard,
  TaskCardReorderItem,
  TaskCardReorderList,
  TaskListGroup,
  TaskListItem,
  TaskViewToggle,
  type TaskView,
} from "../../index";

afterEach(cleanup);

function TaskBoardViewSwitch() {
  const [view, setView] = useState<TaskView>("board");
  const [order, setOrder] = useState(["Task A", "Task B", "Task C"]);

  return (
    <div className="flex h-[640px] w-[960px] flex-col bg-primary p-md">
      <div className="flex shrink-0 items-center justify-end p-md">
        <TaskViewToggle onChange={setView} value={view} />
      </div>
      <div className="min-h-0 flex-1">
        {view === "board" ? (
          <div className="size-full" data-testid="task-board-view">
            <TaskBoard className="size-full" scrollAreaProps={{ edgeEffect: "mask" }}>
              <TaskBoardColumn count={order.length} icon={<span />} label="In progress">
                <TaskCardReorderList ids={order} onReorder={setOrder}>
                  {order.map((title) => (
                    <TaskCardReorderItem id={title} key={title}>
                      <TaskCard
                        footer="Updated May 9"
                        icon={<span />}
                        interactive
                        title={title}
                      />
                    </TaskCardReorderItem>
                  ))}
                </TaskCardReorderList>
              </TaskBoardColumn>
              <TaskBoardColumn
                count={0}
                emptyState="No tasks"
                icon={<span />}
                label="Cancel"
              />
            </TaskBoard>
          </div>
        ) : (
          <div data-testid="task-list-view">
            <TaskListGroup
              count={order.length}
              defaultOpen
              icon={<span />}
              label="In progress"
            >
              {order.map((title) => (
                <TaskListItem
                  icon={<span />}
                  key={title}
                  layout="content"
                  tail="Updated May 9"
                  title={title}
                />
              ))}
            </TaskListGroup>
          </div>
        )}
      </div>
    </div>
  );
}

describe("TaskBoard layout and view switch", () => {
  it("switches between board and list views in real browser layout", async () => {
    await page.viewport(1040, 720);
    render(<TaskBoardViewSwitch />);

    await expect.element(page.getByTestId("task-board-view")).toBeVisible();
    await expect.element(page.getByText("No tasks")).toBeVisible();
    await expect.element(page.getByText("Task A")).toBeVisible();

    const listButton = page.getByRole("button", { name: /List/i });
    await userEvent.click(listButton);
    await expect.element(page.getByTestId("task-list-view")).toBeVisible();
    await expect.element(page.getByTestId("task-board-view")).not.toBeInTheDocument();
    await expect.element(page.getByText("No tasks")).not.toBeInTheDocument();
    await expect.element(page.getByText("Task B")).toBeVisible();
  });
});
