import "@comma/ui/styles.css";
import type { WorkspaceApiKey } from "@comma/core/contract";
import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, expect, it, vi } from "vitest";
import { page, userEvent } from "vitest/browser";
import { useWorkspaceApiKeysCategory } from "../components/inbound-api/useWorkspaceApiKeysCategory";
import { SettingsCategory } from "./settingsHarness";

const call = vi.hoisted(() => vi.fn());
vi.mock("@comma/core-client", async (importOriginal) => ({
  ...(await importOriginal<typeof import("@comma/core-client")>()),
  useCall: () => call,
}));

const session = new AbortController();
const record: WorkspaceApiKey = {
  key_id: "key-1",
  name: "VeryLongAPIKeyNameForWorkspaceAutomation".repeat(2),
  prefix: "salix_ak_abcdef",
  status: "active",
  kind: "api",
  created_by: "comma_user:fixture",
  created_at: 1700000000,
  updated_at: 1700000000,
  last_used_at: null,
  expires_at: null,
  base_url: "https://salix.example.com/v1",
};
const secret = "salix_ak_abcdef0123456789abcdef0123456789abcdef0123456789";

function Page() {
  const category = useWorkspaceApiKeysCategory(
    "team",
    true,
    session.signal,
    true,
    () => undefined
  );
  return <SettingsCategory category={category} />;
}

async function settleLayout() {
  await document.fonts.ready;
  const finite = document
    .getAnimations()
    .filter(
      (animation) =>
        animation.playState === "running" &&
        Number.isFinite(animation.effect?.getComputedTiming().endTime)
    );
  await Promise.allSettled(finite.map((animation) => animation.finished));
}

afterEach(cleanup);

it.each([1280, 360])(
  "fits and keeps list geometry when dialogs open at %ipx",
  async (width) => {
    await page.viewport(width, 800);
    call.mockImplementation(async (name: string) =>
      name === "workspaceApiKeys.list"
        ? [record]
        : { ...record, key_id: "key-2", key: secret }
    );
    render(<Page />);
    const row = page.getByText(record.name, { exact: true });
    await expect.element(row).toBeVisible();
    await settleLayout();
    const element = row.element() as HTMLElement;
    expect(element.scrollWidth).toBeLessThanOrEqual(element.clientWidth + 1);
    const position = element.getBoundingClientRect();
    expect(position.left).toBeGreaterThanOrEqual(0);
    expect(position.right).toBeLessThanOrEqual(width);
    await userEvent.click(page.getByRole("button", { name: "Create API key" }));
    const form = page.getByRole("dialog", { name: "Create API key" });
    await expect.element(form).toBeVisible();
    await settleLayout();
    const bounds = form.element().getBoundingClientRect();
    expect(bounds.left).toBeGreaterThanOrEqual(0);
    expect(bounds.right).toBeLessThanOrEqual(width);
    expect(
      Math.abs(element.getBoundingClientRect().top - position.top)
    ).toBeLessThanOrEqual(0.5);
    await userEvent.fill(form.getByRole("textbox", { name: "Name" }), "Script");
    await userEvent.click(form.getByRole("button", { name: "Create API key" }));
    const reveal = page.getByRole("dialog", { name: "Save API key" });
    await expect.element(reveal.getByText(secret)).toBeVisible();
    await settleLayout();
    const revealBox = reveal.element() as HTMLElement;
    expect(revealBox.scrollWidth).toBeLessThanOrEqual(revealBox.clientWidth + 1);
    expect(revealBox.getBoundingClientRect().right).toBeLessThanOrEqual(width);
  }
);
