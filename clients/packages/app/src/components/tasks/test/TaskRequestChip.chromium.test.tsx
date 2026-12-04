import "@comma/ui/styles.css";
import "@comma/app/styles.css";

import { CommaI18nProvider } from "@comma/i18n/react";
import { TaskListItem } from "@comma/ui/components/TaskListItem";
import { CircleCheckIcon } from "@comma/ui/components/icons";
import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, expect, it } from "vitest";
import { page } from "vitest/browser";
import { TaskRequestChip } from "../taskChips";

afterEach(cleanup);

function measureAvatarInsets(chip: Element) {
  const chipRect = chip.getBoundingClientRect();
  const style = getComputedStyle(chip);
  const borderLeft = Number.parseFloat(style.borderLeftWidth);
  const borderTop = Number.parseFloat(style.borderTopWidth);
  const borderBottom = Number.parseFloat(style.borderBottomWidth);
  const avatarRect = chip
    .querySelector(".comma-user-avatar > span")!
    .getBoundingClientRect();

  return {
    left: avatarRect.left - (chipRect.left + borderLeft),
    top: avatarRect.top - (chipRect.top + borderTop),
    bottom: chipRect.bottom - borderBottom - avatarRect.bottom,
  };
}

it("keeps the circular avatar concentric with the pill edge in list rows and standalone chips", async () => {
  await page.viewport(640, 240);
  const { getByTestId } = render(
    <CommaI18nProvider>
      <div className="flex flex-col gap-lg bg-main-panel-bg p-lg">
        <TaskListItem
          as="button"
          badges={
            <TaskRequestChip
              direction="from"
              name="lin@example.com"
              nested
              testId="row-request-chip"
            />
          }
          icon={<CircleCheckIcon className="size-4" />}
          title="Shader motion"
        />
        <div>
          <TaskRequestChip
            direction="from"
            name="lin@example.com"
            testId="card-request-chip"
          />
        </div>
      </div>
    </CommaI18nProvider>
  );

  const rowInsets = measureAvatarInsets(getByTestId("row-request-chip"));
  expect(Math.abs(rowInsets.left - rowInsets.top)).toBeLessThanOrEqual(1);
  expect(Math.abs(rowInsets.top - rowInsets.bottom)).toBeLessThanOrEqual(1);

  const cardInsets = measureAvatarInsets(getByTestId("card-request-chip"));
  expect(Math.abs(cardInsets.left - cardInsets.top)).toBeLessThanOrEqual(1);
  expect(Math.abs(cardInsets.top - cardInsets.bottom)).toBeLessThanOrEqual(1);
});
