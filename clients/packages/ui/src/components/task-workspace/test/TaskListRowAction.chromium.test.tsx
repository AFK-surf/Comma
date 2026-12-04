import "@comma/ui/styles.css";

import { initializeCommaI18n } from "@comma/i18n";
import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { page, userEvent } from "vitest/browser";
import { Tag } from "../../tag";
import { TaskWorkspace, type TaskWorkspaceTask } from "../TaskWorkspace";

const DEC_4_MS = Date.UTC(2026, 11, 4, 12, 0, 0);

function makeTask(
  id: string,
  statusBucket: TaskWorkspaceTask["statusBucket"],
  title: string,
  extra: Partial<TaskWorkspaceTask> = {}
): TaskWorkspaceTask {
  return {
    activityStatus: statusBucket === "in_progress" ? "active" : "idle",
    conversationId: `conv-${id}`,
    groupId: "group-1",
    id,
    messages: [],
    statusBucket,
    title,
    updatedAt: DEC_4_MS,
    workspaceId: "ws-1",
    ...extra,
  };
}

describe("TaskWorkspace list row action layout", () => {
  beforeEach(() => {
    initializeCommaI18n(["en"]);
  });

  afterEach(async () => {
    cleanup();
    await page.viewport(1280, 720);
  });

  it("centres the More button at the row end without covering the updated date", async () => {
    await page.viewport(960, 480);

    const tasks: TaskWorkspaceTask[] = [
      makeTask("task-running", "in_progress", "Build release pipeline checks", {
        archiveAction: {
          disabledReason: "Finish this task before archiving",
          run: vi.fn().mockResolvedValue(undefined),
        },
      }),
      makeTask("task-review-1", "needs_review", "Redesign mobile navigation flow", {
        archiveAction: { run: vi.fn().mockResolvedValue(undefined) },
      }),
      makeTask("task-review-2", "needs_review", "Refine onboarding summary copy", {
        archiveAction: { run: vi.fn().mockResolvedValue(undefined) },
      }),
    ];

    const { container } = render(
      <div
        className="bg-primary p-xl"
        style={{ width: 920, height: 420, display: "flex", flexDirection: "column" }}
      >
        <TaskWorkspace
          renderTaskBadges={(task) =>
            task.id === "task-review-1" ? (
              <>
                <Tag size="sm">Work</Tag>
                <Tag size="sm">Research</Tag>
                <Tag size="sm">Comma</Tag>
              </>
            ) : null
          }
          initialView="list"
          tasks={tasks}
        />
      </div>
    );

    const reviewRow = container.querySelector<HTMLElement>(
      '[data-task-navigation-id="task-review-1"]'
    )!;
    const runningRow = container.querySelector<HTMLElement>(
      '[data-task-navigation-id="task-running"]'
    )!;
    const reviewTail = reviewRow.querySelector<HTMLElement>(
      '[data-slot="task-list-item-tail"] > span'
    )!;
    const runningTail = runningRow.querySelector<HTMLElement>(
      '[data-slot="task-list-item-tail"] > span'
    )!;
    const moreButton = reviewRow.parentElement!.querySelector<HTMLButtonElement>(
      'button[aria-label="Archive task"]'
    )!;

    await userEvent.hover(moreButton);

    const rowRect = reviewRow.getBoundingClientRect();
    const tailRect = reviewTail.getBoundingClientRect();
    const runningTailRect = runningTail.getBoundingClientRect();
    const buttonRect = moreButton.getBoundingClientRect();

    // The More button must sit cleanly to the right of the date without overlapping it.
    expect(buttonRect.left).toBeGreaterThanOrEqual(tailRect.right + 4);
    // The More button must be vertically centred on the row.
    const rowMidY = (rowRect.top + rowRect.bottom) / 2;
    const buttonMidY = (buttonRect.top + buttonRect.bottom) / 2;
    expect(Math.abs(buttonMidY - rowMidY)).toBeLessThanOrEqual(1.5);
    // Rows with and without a menu keep their dates right-aligned to the same edge.
    expect(Math.abs(runningTailRect.right - tailRect.right)).toBeLessThanOrEqual(1);
  });
});
