import type { WorkspaceApiKey } from "@comma/core/contract";
import { render, screen, within } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { beforeEach, expect, it, vi } from "vitest";
import { useWorkspaceApiKeysCategory } from "../components/inbound-api/useWorkspaceApiKeysCategory";
import { SettingsCategory } from "./settingsHarness";

const { call, copy } = vi.hoisted(() => ({ call: vi.fn(), copy: vi.fn() }));

vi.mock("@comma/core-client", async (importOriginal) => ({
  ...(await importOriginal<typeof import("@comma/core-client")>()),
  useCall: () => call,
}));
vi.mock("../nativePlatformActions", async (importOriginal) => ({
  ...(await importOriginal<typeof import("../nativePlatformActions")>()),
  nativePlatformClipboard: { writeText: copy },
}));

const record: WorkspaceApiKey = {
  key_id: "key-1",
  name: "Automation",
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
const secret = "salix_ak_fixture_plaintext";
const signal = new AbortController().signal;

function Page({ workspace }: { workspace: string }) {
  const category = useWorkspaceApiKeysCategory(
    workspace,
    true,
    signal,
    workspace === "team",
    () => undefined
  );
  return <SettingsCategory category={category} />;
}

beforeEach(() => {
  call.mockReset();
  copy.mockReset();
});

it("shows key metadata and revokes only after confirmation", async () => {
  call.mockImplementation(async (name: string) =>
    name === "workspaceApiKeys.list" ? [record] : { deleted: true }
  );
  const user = userEvent.setup();
  render(<Page workspace="team" />);
  expect(await screen.findByText("Automation")).toBeTruthy();
  expect(screen.getByText(record.prefix)).toBeTruthy();
  expect(screen.getByText("Last used: Never")).toBeTruthy();
  expect(call).toHaveBeenCalledWith(
    "workspaceApiKeys.list",
    { workspace: "team" },
    expect.any(AbortSignal)
  );
  await user.click(screen.getByRole("button", { name: "View key details" }));
  const detail = await screen.findByRole("dialog", { name: "View key details" });
  expect(within(detail).getByText("Created")).toBeTruthy();
  expect(within(detail).getByText("Never expires")).toBeTruthy();
  await user.click(within(detail).getByRole("button", { name: "Done" }));
  await user.click(screen.getByRole("button", { name: "Revoke" }));
  const confirm = await screen.findByRole("dialog", { name: "Revoke" });
  expect(call).toHaveBeenCalledTimes(1);
  await user.click(within(confirm).getByRole("button", { name: "Confirm revoke" }));
  expect(call).toHaveBeenCalledWith(
    "workspaceApiKeys.delete",
    { workspace: "team", keyId: record.key_id },
    expect.any(AbortSignal)
  );
  expect(screen.queryByText("Automation")).toBeNull();
});

it("reveals and copies a new key once, with SDK-specific URLs", async () => {
  call.mockImplementation(async (name: string) =>
    name === "workspaceApiKeys.list" ? [] : { ...record, key: secret }
  );
  copy.mockResolvedValue(undefined);
  const user = userEvent.setup();
  render(<Page workspace="personal" />);
  await screen.findByText("No external API keys yet.");
  await user.click(screen.getByRole("button", { name: "Create API key" }));
  const form = await screen.findByRole("dialog", { name: "Create API key" });
  const create = within(form).getByRole("button", { name: "Create API key" });
  expect(create).toHaveProperty("disabled", true);
  await user.type(within(form).getByRole("textbox", { name: "Name" }), "Automation");
  await user.click(create);
  const reveal = await screen.findByRole("dialog", { name: "Save API key" });
  expect(call).toHaveBeenCalledWith(
    "workspaceApiKeys.create",
    { workspace: "personal", name: "Automation" },
    expect.any(AbortSignal)
  );
  expect(within(reveal).getByText(secret)).toBeTruthy();
  expect(
    within(reveal).getByText('base_url="https://salix.example.com/v1"')
  ).toBeTruthy();
  expect(within(reveal).getByText('base_url="https://salix.example.com"')).toBeTruthy();
  await user.click(within(reveal).getByRole("button", { name: "Copy" }));
  expect(copy).toHaveBeenCalledWith(secret);
  expect(await within(reveal).findByText("Copied")).toBeTruthy();
  await user.click(within(reveal).getByRole("button", { name: "Done" }));
  expect(screen.queryByText(secret)).toBeNull();
  expect(screen.getByText(record.prefix)).toBeTruthy();
});

it("explains the cap and disables creation when 20 keys are listed", async () => {
  call.mockResolvedValue(
    Array.from({ length: 20 }, (_, i) => ({
      ...record,
      key_id: `key-${i}`,
      name: `Key ${i + 1}`,
    }))
  );
  render(<Page workspace="personal" />);
  expect(
    await screen.findByText(
      "This workspace has 20 keys. Revoke a key before creating another."
    )
  ).toBeTruthy();
  expect(screen.getByRole("button", { name: "Create API key" })).toHaveProperty(
    "disabled",
    true
  );
});
