import "@comma/ui/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import { useState } from "react";
import { afterEach, describe, expect, it } from "vitest";
import { page, userEvent } from "vitest/browser";
import { Dropdown } from "../../index";

afterEach(cleanup);

const languageItems = [
  { id: "system", label: "Auto detect" },
  { id: "en", label: "English" },
  { id: "zh-CN", label: "Simplified Chinese" },
];

const longEdgeItems = Array.from({ length: 20 }, (_, index) => ({
  id: `option-${index + 1}`,
  label: `Option ${index + 1}`,
}));

function ContentWidthDropdown() {
  const [value, setValue] = useState("system");
  return (
    <div className="px-3xl pt-7xl pb-3xl">
      <Dropdown
        items={languageItems}
        onChange={setValue}
        placeholder="Select language"
        size="sm"
        value={value}
        width="content"
      />
    </div>
  );
}

describe("Dropdown browser geometry", () => {
  it("opens content-width popover and selects an option", async () => {
    await page.viewport(800, 600);
    render(<ContentWidthDropdown />);

    const trigger = page.getByRole("button", { name: /Auto detect/ });
    await userEvent.click(trigger);

    const listbox = page.getByRole("listbox");
    await expect.element(listbox).toBeVisible();
    const rect = listbox.element().getBoundingClientRect();
    expect(rect.width).toBeGreaterThan(0);
    expect(rect.bottom).toBeLessThanOrEqual(600);

    await userEvent.click(page.getByRole("option", { name: "English" }));
    await expect.element(page.getByRole("button", { name: /English/ })).toBeVisible();
  });

  it("keeps long viewport-edge popover inside the viewport bounds", async () => {
    await page.viewport(800, 480);
    render(
      <div className="fixed right-xl bottom-7xl">
        <Dropdown
          defaultValue="option-3"
          items={longEdgeItems}
          size="sm"
          width="content"
        />
      </div>
    );

    await userEvent.click(page.getByRole("button", { name: /Option 3/ }));
    const listbox = page.getByRole("listbox");
    await expect.element(listbox).toBeVisible();
    const popover = listbox
      .element()
      .closest<HTMLElement>('[data-slot="dropdown-popover"]')!;
    const rect = popover.getBoundingClientRect();
    expect(rect.top).toBeGreaterThanOrEqual(0);
    expect(rect.right).toBeLessThanOrEqual(800);
    expect(rect.bottom).toBeLessThanOrEqual(480);
  });
});
