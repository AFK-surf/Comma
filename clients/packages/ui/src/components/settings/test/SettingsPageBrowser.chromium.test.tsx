import "@comma/ui/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import { useMemo, useState } from "react";
import { afterEach, describe, expect, it } from "vitest";
import { page, userEvent } from "vitest/browser";
import { SettingsPage } from "../SettingsPage";
import { createSettingsRegistry } from "../settingsRegistry";

afterEach(cleanup);

function SettingsPageHarness() {
  const [language, setLanguage] = useState("system");
  const [theme, setTheme] = useState("system");
  const registry = useMemo(
    () =>
      createSettingsRegistry({
        groups: [
          {
            id: "application",
            label: "Application",
            categories: [
              {
                id: "general",
                icon: "general",
                label: "General",
                sections: [
                  {
                    id: "general.application",
                    title: "General",
                    items: [
                      {
                        id: "app.language",
                        title: "Language",
                        description: "Language for the app UI",
                        control: {
                          type: "dropdown",
                          placeholder: "Select language",
                          items: [
                            { id: "system", label: "Auto detect" },
                            { id: "en", label: "English" },
                            { id: "zh-CN", label: "Simplified Chinese" },
                          ],
                          onChange: setLanguage,
                          value: language,
                        },
                      },
                    ],
                  },
                ],
              },
              {
                id: "appearance",
                icon: "appearance",
                label: "Appearance",
                sections: [
                  {
                    id: "appearance.theme",
                    title: "Appearance",
                    items: [
                      {
                        id: "appearance.color-theme",
                        title: "Theme",
                        description: "Choose light, dark, or match your system.",
                        control: {
                          type: "segmented",
                          items: [
                            { id: "light", label: "Light" },
                            { id: "dark", label: "Dark" },
                            { id: "system", label: "Auto" },
                          ],
                          onChange: setTheme,
                          value: theme,
                        },
                      },
                    ],
                  },
                ],
              },
            ],
          },
        ],
      }),
    [language, theme]
  );

  return (
    <div className="h-[720px] w-[1024px] bg-window p-md">
      <SettingsPage
        emptySearchDescription="Try a setting name, description, or related keyword."
        registry={registry}
        searchAriaLabel="Search settings"
        searchPlaceholder="Search settings"
      />
    </div>
  );
}

describe("SettingsPage browser layout", () => {
  it("renders categories, opens language dropdown, and filters via search", async () => {
    await page.viewport(1200, 800);
    const { container } = render(<SettingsPageHarness />);

    await expect.element(page.getByText("Language", { exact: true })).toBeVisible();
    await userEvent.click(page.getByRole("button", { name: /Auto detect/ }));
    await expect.element(page.getByRole("option", { name: "English" })).toBeVisible();
    await userEvent.click(page.getByRole("option", { name: "English" }));

    const search = page.getByRole("searchbox", { name: "Search settings" });
    await userEvent.click(search);
    await userEvent.fill(search, "Theme");
    await expect.element(page.getByRole("button", { name: /Theme/ })).toBeVisible();
    const searchResults = container.querySelector<HTMLElement>(
      '[data-slot="settings-search-results"]'
    );
    expect(searchResults).not.toBeNull();
    expect(searchResults).toHaveTextContent("Theme");
    expect(searchResults).toHaveTextContent("Appearance");
    expect(searchResults).not.toHaveTextContent("Language");

    await userEvent.click(page.getByRole("button", { name: /Theme/ }));
    await expect
      .element(page.getByText("Choose light, dark, or match your system."))
      .toBeVisible();
  });
});
