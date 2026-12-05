import { expect, test as base, type Page } from "@playwright/test";
import { resolve } from "node:path";
const screenshotDir =
  process.env.COMMA_COMPUTE_VISUAL_DIR ||
  resolve(import.meta.dirname, "../../../../test-results/compute-visual");
// Each test loads the preview once. A dev server that finds a dependency its
// scan missed re-bundles and reloads the page under the test, which then
// waits on a second cold load.
const test = base.extend({
  page: async ({ page }, use) => {
    let documentLoads = 0;
    page.on("request", (request) => {
      if (request.isNavigationRequest() && request.frame() === page.mainFrame())
        documentLoads += 1;
    });
    await use(page);
    expect(documentLoads, "the dev server reloaded the preview").toBe(1);
  },
});
const screen = (page: Page, name: string) =>
  expect(page.locator(`[data-compute-screen="${name}"]`)).toBeVisible();
/** This computer's own page, from the Devices list. */
const openLocalDevice = async (page: Page) => {
  await page.locator('[data-slot="device-row"]').first().click();
  await screen(page, "device");
};
/** Sandbox storage & maintenance: in this computer's Sandbox section on its page. */
const openLocalSettings = async (page: Page, label = "沙箱存储与维护") => {
  await openLocalDevice(page);
  await page.getByRole("button", { name: label, exact: true }).click();
};
/** A Shell or service row in the Devices list. */
const workloadRow = (page: Page, name: string, locale: "zh-CN" | "en" = "zh-CN") =>
  page.getByRole("button", {
    name: locale === "en" ? `Open ${name}` : `打开 ${name}`,
    exact: true,
  });
const shot = async (page: Page, name: string) => {
  await page.locator('[data-slot="settings-content"]').screenshot({
    path: resolve(screenshotDir, `${name}.png`),
    animations: "disabled",
  });
};
test("sandbox storage and maintenance render storage and uninstall when healthy", async ({
  page,
}) => {
  await page.goto("/preview.html?scene=ready");
  await screen(page, "home");
  await expect(workloadRow(page, "Default Shell")).toHaveCount(0);
  await expect(workloadRow(page, "Weekly report")).toHaveCount(0);
  await shot(page, "home");
  await openLocalSettings(page);
  await screen(page, "settings");
  await expect(
    page.getByRole("heading", { name: "存储空间", exact: true })
  ).toBeVisible();
  await expect(
    page.getByRole("heading", { name: "维护与恢复", exact: true })
  ).toBeVisible();
  await expect(
    page.getByRole("button", { name: "重启并修复…", exact: true })
  ).toHaveCount(0);
  await expect(
    page.getByRole("button", { name: "重置环境…", exact: true })
  ).toHaveCount(0);
  await expect(
    page.getByRole("button", { name: "卸载组件…", exact: true })
  ).toBeEnabled();
  await shot(page, "settings");
  await page.getByRole("button", { name: "返回", exact: true }).click();
  await screen(page, "home");
});
test("workload dialogs return focus and service ownership stays visible", async ({
  page,
}) => {
  await page.goto("/preview.html?scene=recovery");
  await screen(page, "home");
  await workloadRow(page, "Default Shell").click();
  await screen(page, "workload");
  await shot(page, "workload");
  await page.getByRole("button", { name: "重命名", exact: true }).click();
  await shot(page, "rename-dialog");
  await page.keyboard.press("Escape");
  await expect(page.getByRole("button", { name: "重命名", exact: true })).toBeFocused();
  await page.getByRole("button", { name: "删除 Shell", exact: true }).click();
  await shot(page, "delete-dialog");
  await page.keyboard.press("Escape");
  await page
    .locator('[data-slot="settings-detail-back"]')
    .getByRole("button", { name: "设备", exact: true })
    .click();
  await workloadRow(page, "Weekly report").click();
  await screen(page, "workload");
  await expect(page.getByText("Weekly report service", { exact: true })).toBeVisible();
  await shot(page, "service-owner");
});
test("lost local intent shows the registration candidates to choose", async ({
  page,
}) => {
  await page.goto("/preview.html?scene=lost-intent");
  await openLocalDevice(page);
  await page.getByRole("button", { name: "恢复管理", exact: true }).click();
  await screen(page, "authorization");
  await expect(page.getByText("Studio Mac", { exact: true })).toBeVisible();
  await expect(page.getByText("Travel Mac", { exact: true })).toBeVisible();
  await shot(page, "recovery-candidates");
});

test("a preparing sandbox row renders its owner progress", async ({ page }) => {
  await page.goto("/preview.html?scene=setup");
  await screen(page, "home");
  await openLocalDevice(page);
  const sandbox = page.getByRole("region", { name: "沙箱" });
  await expect(sandbox.getByRole("status").first()).toBeVisible();
  await shot(page, "sandbox-preparing");
});

test("read-only workloads render without creation controls", async ({ page }) => {
  await page.goto("/preview.html?scene=readonly");
  await screen(page, "home");
  await expect(workloadRow(page, "Default Shell")).toBeVisible();
  await openLocalDevice(page);
  await expect(
    page.getByRole("button", { name: "新建 Shell", exact: true })
  ).toHaveCount(0);
});

for (const locale of ["en", "zh-CN"])
  test(`320px ${locale} keeps the actual page inside its viewport`, async ({
    page,
  }) => {
    await page.setViewportSize({ width: 320, height: 900 });
    await page.goto(`/preview.html?locale=${locale}`);
    await screen(page, "home");
    await shot(page, `narrow-${locale}`);
    expect(
      await page
        .locator(".comma-devices")
        .evaluate((el) => el.scrollWidth <= el.clientWidth)
    ).toBe(true);
  });

test("diagnostic status action calls the native owner", async ({ page }) => {
  await page.goto("/preview.html?scene=offline&locale=en");
  await openLocalSettings(page, "Sandbox storage & maintenance");
  await page.getByText("Diagnostic details", { exact: true }).click();
  const refreshCount = () =>
    page.evaluate(() => Number(document.documentElement.dataset.refreshCount || 0));
  const before = await refreshCount();
  await page.getByRole("button", { name: "Check status", exact: true }).click();
  await expect.poll(refreshCount).toBeGreaterThan(before);
});

test("cloud retirement explains local files without claiming deletion", async ({
  page,
}) => {
  await page.goto("/preview.html?scene=cloud-retired");
  await workloadRow(page, "Default Shell").click();
  await screen(page, "workload");
  await expect(page.getByText(/原设备上的数据尚未确认删除/)).toBeVisible();
  await expect(
    page.getByRole("button", { name: "删除 Shell", exact: true })
  ).toHaveCount(0);
  await shot(page, "cloud-retired-local-data");
  await page
    .locator('[data-slot="settings-detail-back"]')
    .getByRole("button", { name: "设备", exact: true })
    .click();
  await expect(workloadRow(page, "Default Shell")).toHaveCount(0);
});

test("offline Shell deletion explains the original device cleanup without reporting deleted", async ({
  page,
}) => {
  await page.goto("/preview.html?scene=deletion-offline");
  await screen(page, "home");
  await expect(page.getByText("等待原 Mac 上线", { exact: true })).toBeVisible();
  await workloadRow(page, "Default Shell").click();
  await screen(page, "workload");
  await expect(
    page.getByText(
      "请重新连接保存此 Shell 的原 Mac，以完成本地文件清理。新工作区连接不能清理旧连接的文件。",
      { exact: true }
    )
  ).toBeVisible();
  await expect(page.getByText("已删除", { exact: true })).toHaveCount(0);
  await shot(page, "deletion-offline");
});

test("Shell preparation action stays visible without the retired Advanced disclosure", async ({
  page,
}) => {
  await page.goto("/preview.html?scene=shell-failed&locale=en");
  await workloadRow(page, "Default Shell", "en").click();
  await expect(
    page.getByRole("button", { name: "Retry preparation", exact: true })
  ).toBeEnabled();
  await expect(page.getByRole("button", { name: "Advanced", exact: true })).toHaveCount(
    0
  );
});

test("local component maintenance does not replace an unassociated Shell owner status", async ({
  page,
}) => {
  await page.goto("/preview.html?scene=maintenance-active&locale=en");
  await workloadRow(page, "Default Shell", "en").click();
  await screen(page, "workload");
  await expect(
    page.getByText("Status needs confirmation", { exact: true })
  ).toHaveCount(0);
  await expect(page.getByText("Ready to use", { exact: true })).toBeVisible();
});

test("a refused reinstall names the data and offers only the reset", async ({
  page,
}) => {
  await page.goto("/preview.html?scene=maintenance-refused");
  await screen(page, "home");
  await openLocalDevice(page);
  await expect(
    page
      .getByText("这台 Mac 上的数据与可用版本不兼容。可以删除数据并重新安装。")
      .first()
  ).toBeVisible();
  await shot(page, "maintenance-refused-card");
  await page.getByRole("button", { name: "沙箱存储与维护", exact: true }).click();
  await screen(page, "settings");
  await expect(
    page.getByRole("button", { name: "重置环境…", exact: true })
  ).toBeEnabled();
  await expect(page.getByRole("button", { name: "继续维护", exact: true })).toHaveCount(
    0
  );
  await shot(page, "maintenance-refused-settings");
});

test("reinstall after clearing the data does not promise to keep it", async ({
  page,
}) => {
  await page.goto("/preview.html?scene=maintenance-data-cleared");
  await screen(page, "home");
  await openLocalSettings(page);
  await screen(page, "settings");
  await expect(
    page.getByRole("button", { name: "重新安装", exact: true })
  ).toBeEnabled();
  await expect(
    page.getByRole("button", { name: "保留数据并重新安装", exact: true })
  ).toHaveCount(0);
  await shot(page, "maintenance-data-cleared-settings");
});

test("keyboard rename returns focus to the workload actions", async ({ page }) => {
  await page.goto("/preview.html?scene=recovery");
  await screen(page, "home");
  await workloadRow(page, "Default Shell").click();
  await screen(page, "workload");
  const rename = page.getByRole("button", { name: "重命名", exact: true });
  await rename.focus();
  await page.keyboard.press("Enter");
  await expect(page.getByRole("textbox", { name: "名称", exact: true })).toBeFocused();
  await page.keyboard.press("Escape");
  await expect(rename).toBeFocused();
});

test("device access levels say what each allows inside the menu", async ({ page }) => {
  await page.setViewportSize({ width: 680, height: 900 });
  await page.goto("/preview.html?scene=ready");
  await openLocalDevice(page);
  await page.getByRole("button", { name: /访问权限/ }).click();
  // Access is one of Off, Read and Full, each option with what it allows.
  const options = page.getByRole("option");
  await expect(options).toHaveCount(3);
  const width = page.viewportSize()!.width;
  for (const option of await options.all()) {
    const box = (await option.boundingBox())!;
    expect(box.x + box.width).toBeLessThanOrEqual(width);
  }
  await shot(page, "access-menu");
});

test("long workload names stay readable in a narrow list and detail", async ({
  page,
}) => {
  await page.setViewportSize({ width: 320, height: 900 });
  await page.goto("/preview.html?scene=long-names&locale=en");
  const workload = workloadRow(
    page,
    "A very long Shell name 工作负载名称需要完整可读 with useful identifying details",
    "en"
  );
  await expect(workload).toBeVisible();
  expect(
    await page
      .locator(".comma-devices")
      .evaluate((el) => el.scrollWidth <= el.clientWidth)
  ).toBe(true);
  await workload.scrollIntoViewIfNeeded();
  const bounds = await workload.boundingBox();
  expect(bounds!.x + bounds!.width).toBeLessThanOrEqual(320);
  await shot(page, "long-name-list");
  await workload.click();
  await screen(page, "workload");
  await shot(page, "long-name-detail");
});

test("delete refusal stays in its confirmation and clears when closed", async ({
  page,
}) => {
  await page.goto("/preview.html?scene=delete-refused&locale=en");
  await workloadRow(page, "Default Shell", "en").click();
  await screen(page, "workload");
  await page.getByRole("button", { name: "Delete Shell", exact: true }).click();
  const dialog = page.getByRole("dialog");
  await expect(
    dialog.getByRole("heading", { name: "Delete Default Shell", exact: true })
  ).toBeVisible();
  await dialog.getByRole("button", { name: "Delete", exact: true }).click();
  await expect(
    dialog.getByText(
      "This workload shares its runtime with other workloads and cannot be deleted separately.",
      { exact: true }
    )
  ).toBeVisible();
  await expect(page.getByRole("alert")).toHaveCount(1);
  await shot(page, "delete-refused");
  await page.keyboard.press("Escape");
  await expect(page.getByRole("alert")).toHaveCount(0);
  await shot(page, "delete-refused-closed");
});

test("a known uncertain deletion continues the original operation without another confirmation", async ({
  page,
}) => {
  await page.goto("/preview.html?scene=delete-unknown&locale=en");
  await expect(workloadRow(page, "Default Shell", "en")).toContainText(
    "Deletion result unconfirmed"
  );
  await expect(workloadRow(page, "Weekly report", "en")).toHaveCount(0);
  await workloadRow(page, "Default Shell", "en").click();
  await screen(page, "workload");
  await expect(
    page.getByRole("button", { name: "Delete Shell", exact: true })
  ).toHaveCount(0);
  await expect(
    page.getByRole("button", { name: "Continue deletion", exact: true })
  ).toBeVisible();
  await expect(page.getByRole("status")).toHaveText("Deletion result unconfirmed");
  await expect(page.getByRole("alert")).toHaveCount(0);
  await shot(page, "delete-unknown-details");
  await page.getByRole("button", { name: "Continue deletion", exact: true }).click();
  await expect(page.getByText("Deleting", { exact: true })).toBeVisible();
  await expect(page.getByRole("alert")).toHaveCount(0);
  await shot(page, "delete-continued");
});

test("delete confirmation omits a generic unnamed device", async ({ page }) => {
  await page.goto("/preview.html?scene=unknown-location&locale=en");
  await workloadRow(page, "Default Shell", "en").click();
  await screen(page, "workload");
  await page.getByRole("button", { name: "Delete Shell", exact: true }).click();
  const dialog = page.getByRole("dialog");
  await expect(
    dialog.getByRole("heading", { name: "Delete Default Shell", exact: true })
  ).toBeVisible();
  await expect(dialog.getByText(/Location:/)).toHaveCount(0);
  await shot(page, "delete-unnamed-device");
});

test("an unreadable owner keeps uncertain deletion query-only", async ({ page }) => {
  const scene = "delete-owner-unreadable";
  await page.goto(`/preview.html?scene=${scene}&locale=en`);
  await workloadRow(page, "Default Shell", "en").click();
  await screen(page, "workload");
  await expect(
    page.getByRole("button", { name: "Check status", exact: true })
  ).toBeVisible();
  await expect(
    page.getByRole("button", { name: "Continue deletion", exact: true })
  ).toHaveCount(0);
  await page.getByRole("button", { name: "Check status", exact: true }).click();
  await expect(
    page.getByRole("button", { name: "Delete Shell", exact: true })
  ).toHaveCount(0);
  await shot(page, `${scene}-details`);
});

test("paused observation uses the existing refresh control to continue checking", async ({
  page,
}) => {
  await page.goto("/preview.html?scene=observation-paused&locale=en");
  const resume = page.getByRole("button", { name: "Continue checking", exact: true });
  await expect(resume).toBeVisible();
  const row = workloadRow(page, "Default Shell", "en");
  await expect(row).toContainText("Preparing");
  await expect(row.locator('output[aria-busy="true"]')).toHaveCount(0);
  await shot(page, "observation-paused");
  await resume.click();
});

test("a legacy deletion opens the existing confirmation for the displayed workload", async ({
  page,
}) => {
  await page.goto("/preview.html?scene=delete-query-only&locale=en");
  await workloadRow(page, "Default Shell", "en").click();
  await screen(page, "workload");
  const reconfirm = page.getByRole("button", {
    name: "Confirm deletion again",
    exact: true,
  });
  await expect(reconfirm).toBeVisible();
  await expect(
    page.getByRole("button", { name: "Continue deletion", exact: true })
  ).toHaveCount(0);
  await reconfirm.click();
  const dialog = page.getByRole("dialog");
  await expect(
    dialog.getByRole("heading", { name: "Delete Default Shell", exact: true })
  ).toBeVisible();
  await shot(page, "legacy-delete-confirmation");
  await dialog.getByRole("button", { name: "Cancel", exact: true }).click();
  await reconfirm.click();
  await dialog.getByRole("button", { name: "Delete", exact: true }).click();
  await expect(page.getByText("Deleting", { exact: true })).toBeVisible();
});

test("an uninstalled Agent VMM shows one reinstall action and no unresolvable local state", async ({
  page,
}) => {
  await page.goto("/preview.html?scene=host-uninstalled");
  await screen(page, "home");
  await openLocalDevice(page);
  const row = page.getByRole("region", { name: "沙箱", exact: true });
  await expect(row.getByText("Agent VMM 已卸载", { exact: true })).toBeVisible();
  await expect(
    row.getByRole("button", { name: "保留数据并重新安装", exact: true })
  ).toBeVisible();
  await expect(row.getByRole("button", { name: "检查状态", exact: true })).toHaveCount(
    0
  );
  await shot(page, "host-uninstalled-home");
  await page.getByRole("button", { name: "沙箱存储与维护", exact: true }).click();
  await screen(page, "settings");
  await expect(
    page.getByText("重新安装后可查看数据盘用量。", { exact: true })
  ).toHaveCount(1);
  await expect(
    page.getByRole("button", { name: "保留数据并重新安装", exact: true })
  ).toBeVisible();
  await shot(page, "host-uninstalled-settings");
});
