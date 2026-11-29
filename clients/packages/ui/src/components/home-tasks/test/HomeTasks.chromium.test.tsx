import "@comma/ui/styles.css";

import { act, cleanup, fireEvent, render } from "@comma/test-utils/render";
import { afterEach, describe, expect, it } from "vitest";
import { page } from "vitest/browser";
import type { TaskSummaryViewModel } from "../../task-workspace";
import { HomeTasks } from "../HomeTasks";

afterEach(async () => {
  cleanup();
  await page.viewport(1280, 720);
});

function makeTask(
  id: string,
  statusBucket: TaskSummaryViewModel["statusBucket"],
  title: string,
  updatedAt: number,
  extra: Partial<TaskSummaryViewModel> = {}
): TaskSummaryViewModel {
  return {
    activityStatus: statusBucket === "in_progress" ? "active" : "queued",
    id,
    statusBucket,
    title,
    updatedAt,
    ...extra,
  };
}

const INITIAL: TaskSummaryViewModel[] = [
  makeTask("review-1", "needs_review", "Review Task 1", 10),
  makeTask("run-1", "in_progress", "Running Task 1", 9),
  makeTask("loop-1", "loops", "Daily 8am: comma.surf traffic report", 8, {
    loopStanding: {
      kind: "scheduled",
      text: "Every day at 8:00 AM",
      nextRunText: "Next run Nov 30, 8:00 AM",
    },
  }),
  makeTask("loop-2", "loops", "Hourly check: staging health", 7, {
    loopStanding: {
      kind: "scheduled",
      text: "Every hour",
      nextRunText: "Next run in 15 min",
    },
  }),
  makeTask("done-1", "done", "Done Task 1", 6),
];

function cardOrder(container: HTMLElement) {
  return [
    ...container.querySelectorAll<HTMLElement>('[data-testid="home-tasks-group"]'),
  ].map((group) => [
    group.dataset.group,
    ...[...group.querySelectorAll<HTMLElement>('[data-testid="home-task-card"]')].map(
      (card) => card.getAttribute("aria-label")
    ),
  ]);
}

describe("HomeTasks foreground/background layout", () => {
  it("never stacks FLIP animations or displaces cards when status changes and a task arrives", async () => {
    await page.viewport(360, 780);
    const { container, rerender } = render(
      <div
        style={{ width: 340, height: 740, display: "flex", flexDirection: "column" }}
      >
        <HomeTasks onOpenTask={() => {}} tasks={INITIAL} />
      </div>
    );

    const doneHeader = container.querySelector<HTMLButtonElement>(
      '[data-group="done"] h3 button'
    )!;
    fireEvent.click(doneHeader);

    // Status change (run-1 in_progress -> done) + new loop arrival in the same update.
    rerender(
      <div
        style={{ width: 340, height: 740, display: "flex", flexDirection: "column" }}
      >
        <HomeTasks
          onOpenTask={() => {}}
          tasks={[
            makeTask("review-1", "needs_review", "Review Task 1", 10),
            makeTask("run-1", "done", "Running Task 1", 11),
            INITIAL[2]!,
            makeTask("loop-3", "loops", "New Loop 3", 12, {
              loopStanding: {
                kind: "scheduled",
                text: "Every hour",
                nextRunText: "Next run soon",
              },
            }),
            INITIAL[4]!,
          ]}
        />
      </div>
    );

    const loopItems = [
      ...container.querySelectorAll<HTMLElement>(
        '[data-group="loops"] li.comma-home-tasks-item'
      ),
    ];
    expect(loopItems).toHaveLength(2);
    // At most one FLIP animation on the moved sibling (never double-stacked from setNewIds).
    const flipAnims = loopItems[0]!
      .getAnimations()
      .filter((animation) => !(animation instanceof CSSTransition));
    expect(flipAnims.length).toBeLessThanOrEqual(1);

    for (const item of loopItems) {
      for (const animation of item.getAnimations()) {
        animation.finish();
      }
    }
    for (const item of loopItems) {
      expect(getComputedStyle(item).transform).toBe("none");
      expect(getComputedStyle(item).opacity).toBe("1");
    }

    // Cards must sit sequentially with positive heights and no vertical overlap.
    const firstRect = loopItems[0]!.getBoundingClientRect();
    const secondRect = loopItems[1]!.getBoundingClientRect();
    expect(firstRect.height).toBeGreaterThan(50);
    expect(secondRect.height).toBeGreaterThan(50);
    expect(secondRect.top).toBeGreaterThanOrEqual(firstRect.bottom);
  });

  it("recovers cleanly from content-visibility: hidden pause and window blur while hovered", async () => {
    await page.viewport(360, 780);
    const { container, rerender } = render(
      <div
        data-comma-surface-paused={undefined}
        style={{ width: 340, height: 740, display: "flex", flexDirection: "column" }}
      >
        <HomeTasks active onOpenTask={() => {}} tasks={INITIAL} />
      </div>
    );

    const board = container.querySelector<HTMLElement>(
      '[data-testid="home-tasks-board"]'
    )!;
    fireEvent.pointerEnter(board, { pointerType: "mouse" });
    expect(board.dataset.held).toBe("true");

    // Window blurs while pointer is over the board: hold releases immediately.
    act(() => {
      window.dispatchEvent(new Event("blur"));
    });
    expect(board.dataset.held).toBeUndefined();

    // Pause surface with content-visibility: hidden and mutate tasks while paused.
    const updated: TaskSummaryViewModel[] = [
      makeTask("review-1", "needs_review", "Review Task 1", 10),
      makeTask("run-1", "needs_review", "Running Task 1", 11),
      INITIAL[2]!,
      makeTask("loop-3", "loops", "New Loop 3", 12, {
        loopStanding: {
          kind: "scheduled",
          text: "Every hour",
          nextRunText: "Next run soon",
        },
      }),
      INITIAL[4]!,
    ];
    rerender(
      <div
        data-comma-surface-paused="true"
        style={{
          width: 340,
          height: 740,
          display: "flex",
          flexDirection: "column",
          contentVisibility: "hidden",
        }}
      >
        <HomeTasks active={false} onOpenTask={() => {}} tasks={updated} />
      </div>
    );

    // Return to foreground: every card is immediately in its new group, visible,
    // with zero stale FLIP transforms or stuck opacity.
    rerender(
      <div
        style={{ width: 340, height: 740, display: "flex", flexDirection: "column" }}
      >
        <HomeTasks active onOpenTask={() => {}} tasks={updated} />
      </div>
    );

    expect(cardOrder(container)).toEqual([
      ["needs_review", "Review Task 1", "Running Task 1"],
      ["loops", "Daily 8am: comma.surf traffic report", "New Loop 3"],
      ["done", "Done Task 1"],
    ]);

    const allItems = [
      ...container.querySelectorAll<HTMLElement>("li.comma-home-tasks-item"),
    ];
    for (const item of allItems) {
      const style = getComputedStyle(item);
      const rect = item.getBoundingClientRect();
      expect(style.opacity).toBe("1");
      expect(style.transform).toBe("none");
      expect(rect.height).toBeGreaterThan(40);
      expect(
        item.getAnimations().filter((a) => !(a instanceof CSSTransition))
      ).toHaveLength(0);
    }
  });
});
