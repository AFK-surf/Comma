import { hostedDriveRoutes } from "./fixtures/hosted-drive";
import { useWebShell } from "./fixtures/web-shell";
import { expect, test, type Page } from "@playwright/test";

// The account's `home_spaces_enabled` switch from Settings to the window: off it is the shell before it, on the page
// sidebars fold from the window's own row.

const shell = useWebShell();

const spacesSwitch = (page: Page) =>
  page.getByRole("switch", { name: "Enable Home Spaces & Widgets" });

const goTo = (page: Page, hash: string) =>
  page.evaluate((next) => {
    window.location.hash = next;
  }, hash);

test("Home Spaces stays off until its Debug switch turns it on, and follows the account", async ({
  page,
}) => {
  await shell.start({ extraRoutes: hostedDriveRoutes([]) });
  await shell.open("/#/drive");
  const rail = page.getByTestId("drive-space-rail");
  const fold = page.getByTestId("comma-page-sidebar-toggle");
  await expect(rail).toBeVisible();
  await expect(fold).toHaveCount(0);

  await goTo(page, "#/settings?category=debug");
  await expect(spacesSwitch(page)).not.toBeChecked();
  await spacesSwitch(page).press("Space");
  await expect(spacesSwitch(page)).toBeChecked();

  await goTo(page, "#/drive");
  await expect(spacesSwitch(page)).toHaveCount(0);
  await expect(rail).toBeVisible();
  await fold.click();
  await expect(rail).toBeHidden();
  await fold.click();
  await expect(rail).toBeVisible();

  // The account keeps it, not this browser.
  await page.evaluate(() => localStorage.removeItem("comma.homeSpaces"));
  await page.reload();
  await expect(rail).toBeVisible();
  await expect(fold).toBeVisible();

  await goTo(page, "#/settings?category=debug");
  await expect(spacesSwitch(page)).toBeChecked();
  await spacesSwitch(page).press("Space");
  await expect(spacesSwitch(page)).not.toBeChecked();
  await goTo(page, "#/drive");
  await expect(rail).toBeVisible();
  await expect(fold).toHaveCount(0);
});
