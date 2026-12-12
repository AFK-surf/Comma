import "@comma/ui/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, describe, expect, it } from "vitest";
import { page } from "vitest/browser";
import { InboxIcon, LeftRail, ListChecksIcon, PuzzleIcon } from "../../index";
import { HomeFilledIcon } from "../../icons";

afterEach(cleanup);

describe("LeftRail", () => {
  it("marks Home as current page and renders Settings", async () => {
    await page.viewport(640, 640);
    render(
      <div className="flex h-[600px] bg-window">
        <LeftRail />
      </div>
    );

    await expect
      .element(page.getByRole("button", { name: "Home" }))
      .toHaveAttribute("aria-current", "page");
    await expect
      .element(page.getByRole("button", { name: "Plugins" }))
      .not.toHaveAttribute("aria-current");
    await expect.element(page.getByRole("button", { name: "Settings" })).toBeVisible();
  });

  it("renders unread badge on Inbox item when badge is set", async () => {
    await page.viewport(640, 640);
    render(
      <div className="flex h-[600px] bg-window">
        <LeftRail
          items={[
            { icon: <HomeFilledIcon />, id: "home", label: "Home", selected: true },
            { badge: true, icon: <InboxIcon />, id: "inbox", label: "Inbox" },
            { icon: <ListChecksIcon mode="raw" />, id: "tasks", label: "Tasks" },
            { icon: <PuzzleIcon />, id: "plugins", label: "Plugins" },
          ]}
        />
      </div>
    );

    const inbox = page.getByRole("button", { name: "Inbox" });
    await expect.element(inbox).toBeVisible();
    expect(
      inbox.element().querySelector('[data-slot="left-rail-item-badge"]')
    ).not.toBeNull();
  });
});
