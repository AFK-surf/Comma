import "@comma/ui/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, describe, expect, it } from "vitest";
import { page } from "vitest/browser";
import { SettingsIcon } from "../../icons";
import { SettingsSidebar } from "../SettingsSidebar";

afterEach(cleanup);

describe("SettingsSidebar", () => {
  it("renders settings navigation without back link and with zero horizontal search form padding", async () => {
    await page.viewport(480, 1080);
    render(
      <div className="h-[1008px] w-[286px] bg-main-panel-bg">
        <SettingsSidebar
          ariaLabel="Settings sections"
          items={[
            {
              href: "#/settings",
              icon: <SettingsIcon className="size-4.5" />,
              id: "general",
              label: "General",
              selected: true,
            },
          ]}
          searchAriaLabel="Search settings"
          searchPlaceholder="Search settings"
          title="Settings"
        />
      </div>
    );

    await expect
      .element(page.getByRole("complementary", { name: "Settings sections" }))
      .toBeInTheDocument();
    await expect
      .element(page.getByRole("link", { name: "Back to app" }))
      .not.toBeInTheDocument();

    const searchbox = page.getByRole("searchbox", { name: "Search settings" });
    await expect.element(searchbox).toBeInTheDocument();
    const searchForm = searchbox.element().closest("form");
    expect(searchForm).not.toBeNull();
    expect(getComputedStyle(searchForm!).paddingLeft).toBe("0px");
    expect(getComputedStyle(searchForm!).paddingRight).toBe("0px");

    await expect
      .element(page.getByRole("link", { name: "General" }))
      .toHaveAttribute("aria-current", "page");
  });
});
