import { act, fireEvent, render, waitFor, within } from "@comma/test-utils/render";
import { stubProperty } from "@comma/test-utils/stub-property";
import { installUiClock } from "../../../clock";
import { createVirtualUiClock } from "../../../clock/virtual";
import userEvent from "@testing-library/user-event";
import { describe, expect, it, vi } from "vitest";
import type { TaskSummaryViewModel } from "../../task-workspace";
import { HomeTasks } from "../HomeTasks";

function task(
  id: string,
  statusBucket: TaskSummaryViewModel["statusBucket"],
  updatedAt = 1_778_000_000
): TaskSummaryViewModel {
  return {
    activityStatus: "queued",
    id,
    statusBucket,
    title: `Task ${id}`,
    updatedAt,
  };
}

const tasks = [
  task("review-a", "needs_review", 3),
  task("progress-a", "in_progress", 2),
  task("done-a", "done", 1),
];

/** Each shown group's name with the titles of its cards, top to bottom. */
function readBoard(container: HTMLElement) {
  return [
    ...container.querySelectorAll<HTMLElement>('[data-testid="home-tasks-group"]'),
  ].map((group) => [
    group.dataset.group,
    ...within(group)
      .queryAllByTestId("home-task-card")
      .map((card) => card.getAttribute("aria-label")),
  ]);
}

describe("HomeTasks", () => {
  it("shows every group at once: waiting for the reader, running, automated, then done", () => {
    const loop: TaskSummaryViewModel = {
      ...task("loop-daily", "loops", 4),
      loopStanding: { kind: "scheduled", text: "Every day at 9:00 AM" },
    };
    const { container } = render(
      <HomeTasks
        onOpenTask={vi.fn()}
        tasks={[...tasks, loop, task("cancelled-a", "cancelled", 5)]}
      />
    );

    expect(readBoard(container)).toEqual([
      ["needs_review", "Task review-a"],
      ["in_progress", "Task progress-a"],
      ["loops", "Task loop-daily"],
      // Cancelled Tasks finished too; the newest leads.
      ["done", "Task cancelled-a", "Task done-a"],
    ]);
  });

  it("leaves out a group with no Task and says when there is none at all", () => {
    const { container, getByText, rerender } = render(
      <HomeTasks onOpenTask={vi.fn()} tasks={[task("progress-a", "in_progress")]} />
    );
    expect(readBoard(container)).toEqual([["in_progress", "Task progress-a"]]);

    rerender(<HomeTasks onOpenTask={vi.fn()} tasks={[]} />);
    expect(getByText("No tasks")).toBeVisible();
  });

  it("moves a Task to its new group when its status changes, instead of out of view", () => {
    const { container, rerender } = render(
      <HomeTasks onOpenTask={vi.fn()} tasks={tasks} />
    );

    rerender(
      <HomeTasks
        onOpenTask={vi.fn()}
        tasks={[
          tasks[0]!,
          { ...tasks[1]!, statusBucket: "needs_review", updatedAt: 4 },
          tasks[2]!,
        ]}
      />
    );

    expect(readBoard(container)).toEqual([
      ["needs_review", "Task review-a", "Task progress-a"],
      ["done", "Task done-a"],
    ]);
  });

  it("holds every card in place while the pointer is over the board", () => {
    const { container, getByTestId, rerender } = render(
      <HomeTasks onOpenTask={vi.fn()} tasks={tasks} />
    );
    const board = getByTestId("home-tasks-board");
    fireEvent.pointerEnter(board, { pointerType: "mouse" });

    // A status change and a new Task arrive under the pointer.
    const moved = { ...tasks[1]!, statusBucket: "done" as const, updatedAt: 9 };
    rerender(
      <HomeTasks
        onOpenTask={vi.fn()}
        tasks={[task("progress-new", "in_progress", 8), tasks[0]!, moved, tasks[2]!]}
      />
    );
    expect(readBoard(container)).toEqual([
      ["needs_review", "Task review-a"],
      ["in_progress", "Task progress-a"],
      ["done", "Task done-a"],
    ]);

    // Once the pointer leaves, the board catches up.
    fireEvent.pointerLeave(board, { pointerType: "mouse" });
    expect(readBoard(container)).toEqual([
      ["needs_review", "Task review-a"],
      ["in_progress", "Task progress-new"],
      ["done", "Task progress-a", "Task done-a"],
    ]);
  });

  it("holds nothing while loading, so Tasks that load under the pointer show", () => {
    const { container, getByTestId, rerender } = render(
      <HomeTasks onOpenTask={vi.fn()} ready={false} tasks={[]} />
    );
    fireEvent.pointerEnter(getByTestId("home-tasks-board"), { pointerType: "mouse" });

    rerender(<HomeTasks onOpenTask={vi.fn()} ready tasks={tasks} />);

    expect(readBoard(container)).toEqual([
      ["needs_review", "Task review-a"],
      ["in_progress", "Task progress-a"],
      ["done", "Task done-a"],
    ]);
  });

  it("lets go when the last held card leaves, so the next Task shows", () => {
    const only = [task("progress-a", "in_progress", 2)];
    const { container, getByTestId, queryByText, rerender } = render(
      <HomeTasks onOpenTask={vi.fn()} tasks={only} />
    );
    fireEvent.pointerEnter(getByTestId("home-tasks-board"), { pointerType: "mouse" });

    // The card under the pointer is archived: the board gives way to the
    // empty state, and the pointer never leaves the board it was over.
    rerender(<HomeTasks onOpenTask={vi.fn()} tasks={[]} />);
    expect(queryByText("No tasks")).not.toBeNull();

    rerender(
      <HomeTasks onOpenTask={vi.fn()} tasks={[task("progress-b", "in_progress", 3)]} />
    );
    expect(readBoard(container)).toEqual([["in_progress", "Task progress-b"]]);
  });

  it("keeps the eight most recently finished Tasks in view", () => {
    const finished = Array.from({ length: 10 }, (_, index) =>
      task(`done-${index}`, "done", index)
    );
    const { container } = render(<HomeTasks onOpenTask={vi.fn()} tasks={finished} />);

    expect(readBoard(container)).toEqual([
      ["done", ...[9, 8, 7, 6, 5, 4, 3, 2].map((index) => `Task done-${index}`)],
    ]);
  });

  it("folds a group from its header and opens it again", async () => {
    const { container, getByRole } = render(
      <HomeTasks onOpenTask={vi.fn()} tasks={tasks} />
    );
    const header = getByRole("button", { name: /^Recently done/ });
    expect(header).toHaveAttribute("aria-expanded", "true");

    await userEvent.click(header);
    expect(header).toHaveAttribute("aria-expanded", "false");
    expect(readBoard(container).at(-1)).toEqual(["done"]);

    await userEvent.click(header);
    expect(readBoard(container).at(-1)).toEqual(["done", "Task done-a"]);
  });

  it("opens a Task beside the chat, or on its own page with ⌘ or Ctrl held", async () => {
    const onOpenTask = vi.fn();
    const { getByRole } = render(<HomeTasks onOpenTask={onOpenTask} tasks={tasks} />);
    const card = getByRole("button", { name: "Task review-a" });

    await userEvent.click(card);
    expect(onOpenTask).toHaveBeenLastCalledWith(tasks[0], { newPage: false });

    fireEvent.click(card, { metaKey: true });
    expect(onOpenTask).toHaveBeenLastCalledWith(tasks[0], { newPage: true });
    fireEvent.click(card, { ctrlKey: true });
    expect(onOpenTask).toHaveBeenLastCalledWith(tasks[0], { newPage: true });
  });

  it("links to every Task from the header, above the cards", async () => {
    const onShowAll = vi.fn();
    const { getByRole } = render(
      <HomeTasks onOpenTask={vi.fn()} onShowAll={onShowAll} tasks={tasks} />
    );

    const showAll = getByRole("button", { name: "All tasks" });
    expect(showAll.closest("header")).not.toBeNull();
    await userEvent.click(showAll);
    expect(onShowAll).toHaveBeenCalledTimes(1);
  });

  it("shimmers a progress line on a running card and omits it elsewhere", () => {
    const running: TaskSummaryViewModel = {
      ...task("progress-b", "in_progress"),
      activityStatus: "thinking",
    };
    const { getByText, queryByText, rerender } = render(
      <HomeTasks onOpenTask={vi.fn()} tasks={[running]} />
    );
    expect(getByText("Thinking")).toHaveClass("comma-shiny-text");

    // The line is the progress report, so a task that stopped making progress
    // drops it rather than freezing its last activity under the title.
    rerender(
      <HomeTasks onOpenTask={vi.fn()} tasks={[{ ...running, statusBucket: "done" }]} />
    );
    expect(queryByText("Thinking")).toBeNull();
  });

  it("marks Tasks that arrive after the first fill as new, cascading a batch", async () => {
    const { container, rerender } = render(
      <HomeTasks onOpenTask={vi.fn()} tasks={tasks} />
    );
    expect(container.querySelector('[data-state="new"]')).toBeNull();

    rerender(
      <HomeTasks
        onOpenTask={vi.fn()}
        tasks={[
          task("review-new-a", "needs_review", 11),
          task("review-new-b", "needs_review", 10),
          ...tasks,
        ]}
      />
    );

    const fresh = [...container.querySelectorAll<HTMLElement>('[data-state="new"]')];
    expect(fresh.map((item) => item.textContent?.includes("review-new"))).toEqual([
      true,
      true,
    ]);
    expect(
      fresh.map((item) => item.style.getPropertyValue("--comma-home-tasks-new-index"))
    ).toEqual(["0", "1"]);

    // After the pop finishes the cards settle, rejoining the glide.
    await waitFor(
      () => {
        expect(container.querySelector('[data-state="new"]')).toBeNull();
      },
      { timeout: 1_500 }
    );
  });

  it("does not animate the first fill after loading", () => {
    const { container, rerender } = render(
      <HomeTasks onOpenTask={vi.fn()} ready={false} tasks={[]} />
    );

    rerender(<HomeTasks onOpenTask={vi.fn()} ready tasks={tasks} />);

    expect(container.querySelectorAll('[data-testid="home-task-card"]')).toHaveLength(
      3
    );
    expect(container.querySelector('[data-state="new"]')).toBeNull();
  });

  it("measures card offsets only when the cards change", () => {
    const { rerender } = render(<HomeTasks onOpenTask={vi.fn()} tasks={tasks} />);
    const measure = vi.spyOn(HTMLElement.prototype, "offsetTop", "get");

    try {
      // The retained Home re-renders its rail as it pauses behind another
      // page. No card moves, so reading offsets would only force a layout.
      rerender(<HomeTasks onOpenTask={vi.fn()} tasks={tasks} />);
      expect(measure).not.toHaveBeenCalled();

      rerender(
        <HomeTasks
          onOpenTask={vi.fn()}
          tasks={[task("review-c", "needs_review", 4), ...tasks]}
        />
      );
      expect(measure).toHaveBeenCalled();
    } finally {
      measure.mockRestore();
    }
  });

  it("releases a pointer hold on window blur and document hide so background updates apply", () => {
    const { container, getByTestId, rerender } = render(
      <HomeTasks onOpenTask={vi.fn()} tasks={tasks} />
    );
    const board = getByTestId("home-tasks-board");
    fireEvent.pointerEnter(board, { pointerType: "mouse" });
    expect(board).toHaveAttribute("data-held", "true");

    // Switching apps fires blur without pointerleave: release the hold.
    act(() => {
      window.dispatchEvent(new Event("blur"));
    });
    expect(board).not.toHaveAttribute("data-held");

    rerender(
      <HomeTasks
        onOpenTask={vi.fn()}
        tasks={[
          tasks[0]!,
          { ...tasks[1]!, statusBucket: "needs_review", updatedAt: 9 },
          tasks[2]!,
        ]}
      />
    );
    expect(readBoard(container)).toEqual([
      ["needs_review", "Task review-a", "Task progress-a"],
      ["done", "Task done-a"],
    ]);

    // Also releases when the tab becomes hidden via visibilitychange.
    fireEvent.pointerEnter(board, { pointerType: "mouse" });
    expect(board).toHaveAttribute("data-held", "true");
    const hiddenSpy = vi.spyOn(document, "hidden", "get").mockReturnValue(true);
    try {
      act(() => {
        document.dispatchEvent(new Event("visibilitychange"));
      });
      expect(board).not.toHaveAttribute("data-held");
    } finally {
      hiddenSpy.mockRestore();
    }
  });

  it("releases a pointer hold and suppresses arrival animation while inactive", () => {
    const { container, getByTestId, rerender } = render(
      <HomeTasks active onOpenTask={vi.fn()} tasks={tasks} />
    );
    const board = getByTestId("home-tasks-board");
    fireEvent.pointerEnter(board, { pointerType: "mouse" });
    expect(board).toHaveAttribute("data-held", "true");

    // Host surface pauses (e.g. Home behind another route).
    rerender(<HomeTasks active={false} onOpenTask={vi.fn()} tasks={tasks} />);
    expect(board).not.toHaveAttribute("data-held");

    // Updates arriving while paused settle cleanly without starting an entrance.
    const arrived = task("progress-new", "in_progress", 10);
    rerender(
      <HomeTasks active={false} onOpenTask={vi.fn()} tasks={[arrived, ...tasks]} />
    );
    expect(container.querySelector('[data-state="new"]')).toBeNull();
    expect(readBoard(container)).toEqual([
      ["needs_review", "Task review-a"],
      ["in_progress", "Task progress-new", "Task progress-a"],
      ["done", "Task done-a"],
    ]);
  });

  it("does not re-run FLIP when newIds settles or stack FLIP animations on rapid updates", () => {
    const clock = createVirtualUiClock({ frameMs: 16 });
    const restoreClock = installUiClock(clock);
    const cancelFns: ReturnType<typeof vi.fn>[] = [];
    let loopTop = 200;
    const offsetSpy = vi
      .spyOn(HTMLElement.prototype, "offsetTop", "get")
      .mockImplementation(function (this: HTMLElement) {
        if (this.textContent?.includes("Task done-a")) return loopTop;
        return 0;
      });
    const animateSpy = vi.fn(() => {
      const cancel = vi.fn();
      cancelFns.push(cancel);
      return {
        addEventListener: vi.fn(),
        cancel,
        startTime: 1,
      } as unknown as Animation;
    });
    stubProperty(HTMLElement.prototype, "animate", {
      configurable: true,
      value: animateSpy,
      writable: true,
    });
    try {
      const { rerender } = render(<HomeTasks onOpenTask={vi.fn()} tasks={tasks} />);
      expect(animateSpy).not.toHaveBeenCalled();

      // Task moves and a new task arrives: FLIP should run once for done-a (not twice
      // for the synchronous setNewIds render, nor again when the settle timer clears).
      loopTop = 100;
      rerender(
        <HomeTasks
          onOpenTask={vi.fn()}
          tasks={[tasks[0]!, task("review-new", "needs_review", 10), tasks[2]!]}
        />
      );
      expect(animateSpy).toHaveBeenCalledTimes(1);

      act(() => clock.advance(1_000));
      expect(animateSpy).toHaveBeenCalledTimes(1);

      // A second move cancels the prior running FLIP animation before launching the next.
      loopTop = 160;
      rerender(
        <HomeTasks
          onOpenTask={vi.fn()}
          tasks={[
            tasks[0]!,
            task("review-new", "needs_review", 10),
            task("progress-new", "in_progress", 11),
            tasks[2]!,
          ]}
        />
      );
      expect(cancelFns[0]).toHaveBeenCalledTimes(1);
      expect(animateSpy).toHaveBeenCalledTimes(2);
    } finally {
      offsetSpy.mockRestore();
      restoreClock();
    }
  });

  it("cancels FLIP animations when hidden and skips launching FLIP while document is hidden", () => {
    const cancel = vi.fn();
    let doneTop = 200;
    const offsetSpy = vi
      .spyOn(HTMLElement.prototype, "offsetTop", "get")
      .mockImplementation(function (this: HTMLElement) {
        if (this.textContent?.includes("Task done-a")) return doneTop;
        return 0;
      });
    const animateSpy = vi.fn(
      () =>
        ({ addEventListener: vi.fn(), cancel, startTime: null }) as unknown as Animation
    );
    stubProperty(HTMLElement.prototype, "animate", {
      configurable: true,
      value: animateSpy,
      writable: true,
    });
    const hiddenSpy = vi.spyOn(document, "hidden", "get").mockReturnValue(true);
    try {
      const { rerender } = render(<HomeTasks onOpenTask={vi.fn()} tasks={tasks} />);

      doneTop = 100;
      rerender(<HomeTasks onOpenTask={vi.fn()} tasks={[tasks[0]!, tasks[2]!]} />);
      expect(animateSpy).not.toHaveBeenCalled();

      // Return to foreground, start a FLIP animation, then hide: running FLIP cancels.
      hiddenSpy.mockReturnValue(false);
      act(() => {
        document.dispatchEvent(new Event("visibilitychange"));
      });
      doneTop = 180;
      rerender(<HomeTasks onOpenTask={vi.fn()} tasks={tasks} />);
      expect(animateSpy).toHaveBeenCalledTimes(1);

      hiddenSpy.mockReturnValue(true);
      act(() => {
        document.dispatchEvent(new Event("visibilitychange"));
      });
      expect(cancel).toHaveBeenCalledTimes(1);
    } finally {
      offsetSpy.mockRestore();
      hiddenSpy.mockRestore();
    }
  });
});
