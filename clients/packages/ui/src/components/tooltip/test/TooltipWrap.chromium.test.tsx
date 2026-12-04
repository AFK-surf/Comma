import "@comma/ui/styles.css";

import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, expect, it } from "vitest";
import { page } from "vitest/browser";
import { Tooltip } from "../Tooltip";

afterEach(cleanup);

it("wraps a long label at the bubble's width instead of cutting it off", async () => {
  await page.viewport(800, 400);
  const sentence =
    "Hand this to their Comma. Once they accept, their Comma does it and sends you the result.";
  render(
    <Tooltip content={sentence} defaultOpen delay={0}>
      <button type="button">Target</button>
    </Tooltip>
  );
  await expect.element(page.getByRole("tooltip")).toHaveTextContent(sentence);

  const bubble = document.querySelector<HTMLElement>('[data-slot="tooltip-bubble"]')!;
  const label = bubble.querySelector<HTMLElement>("span > span")!;
  // The whole sentence is inside the bubble: nothing overflows its 320px.
  expect(bubble.getBoundingClientRect().width).toBeLessThanOrEqual(320);
  expect(label.scrollWidth).toBeLessThanOrEqual(label.clientWidth);
  expect(label.getBoundingClientRect().right).toBeLessThanOrEqual(
    bubble.getBoundingClientRect().right
  );
});
