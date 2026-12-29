import { hostedDriveRoutes } from "./fixtures/hosted-drive";
import { useWebShell } from "./fixtures/web-shell";
import { expect, test } from "@playwright/test";

// Home Spaces & Widgets is enabled by default for every account, with page sidebars folding from the window's own row.

const shell = useWebShell();

test("Home Spaces shell is enabled by default and folds page sidebars", async ({
  page,
}) => {
  await shell.start({ extraRoutes: hostedDriveRoutes([]) });
  await shell.open("/#/drive");
  const rail = page.getByTestId("drive-space-rail");
  const fold = page.getByTestId("comma-page-sidebar-toggle");
  await expect(rail).toBeVisible();
  await expect(fold).toBeVisible();

  await fold.click();
  await expect(rail).toBeHidden();
  await fold.click();
  await expect(rail).toBeVisible();
});
