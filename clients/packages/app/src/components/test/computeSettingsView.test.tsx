import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { act, render, screen, within } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import type { ComputeNodeState } from "@comma/native-bridge";

const mock = vi.hoisted(() => ({
  available: true,
  state: {
    status: "disabled",
    desiredEnabled: false,
    eligible: true,
    revision: 1,
  } as ComputeNodeState,
  rows: [] as Record<string, unknown>[],
  observationPaused: false,
  refresh: vi.fn(),
  configure: vi.fn(),
  clearCache: vi.fn(),
  retry: vi.fn(),
  workloadRefresh: vi.fn(),
}));

vi.mock("../activeWorkspace", () => ({
  useActiveWorkspaceId: () => "workspace",
}));

vi.mock("../useComputeNode", async (original) => ({
  ...(await original<object>()),
  useComputeNode: () => ({
    available: mock.available,
    loading: false,
    pending: false,
    error: null,
    state: mock.state,
    refresh: mock.refresh,
    configure: mock.configure,
    clearCache: mock.clearCache,
    retry: mock.retry,
  }),
}));

vi.mock("../useComputeWorkloadsSection", () => ({
  useComputeWorkloadsSection: () => ({
    workspaceName: "Workspace A",
    close: vi.fn(),
    canManage: true,
    projection: { environments: [], workloads: mock.rows, can_manage: true },
    error: "",
    items: mock.rows,
    rows: mock.rows,
    observationPaused: mock.observationPaused,
    pending: false,
    refresh: mock.workloadRefresh,
    openCreate: vi.fn(),
    openDetail: vi.fn(),
    workloadLabel: (item: { name?: string; id: string }) => item.name ?? item.id,
    stateLabel: (item: { phase?: string }) =>
      item.phase === "starting" ? "Preparing" : "Ready to use",
    location: () => "Own device",
    problemReason: () => undefined,
    needsRetry: () => false,
    canDelete: () => false,
    openDialog: vi.fn(),
    deleteLabel: () => "Delete",
  }),
}));

import { useComputeSettingsController } from "../useComputeSettingsController";
import { ComputeSettingsView } from "../ComputeSettingsView";

function Harness() {
  const controller = useComputeSettingsController(true, true);
  return (
    <ComputeSettingsView
      controller={controller}
      renderHome={({ host, workloadsFooter }) => (
        <div>
          {host}
          {workloadsFooter}
        </div>
      )}
    />
  );
}

async function show() {
  render(<Harness />);
  await act(async () => {});
  return within(screen.getByRole("region", { name: "Sandbox" }));
}

beforeEach(() => {
  installNativeBridgeMock({ platform: "electron" });
  mock.available = true;
  mock.rows = [];
  mock.observationPaused = false;
  mock.state = {
    status: "disabled",
    desiredEnabled: false,
    eligible: true,
    revision: 1,
  };
  mock.refresh.mockResolvedValue(mock.state);
  mock.configure.mockResolvedValue(mock.state);
  mock.clearCache.mockResolvedValue(mock.state);
  mock.retry.mockResolvedValue(mock.state);
});

afterEach(() => {
  vi.clearAllMocks();
});

it("renders disabled state with description and Enable button", async () => {
  const card = await show();
  expect(
    card.getByText("Run code and commands in a local isolated environment")
  ).toBeTruthy();
  const enable = card.getByRole("button", { name: "Enable" });
  await userEvent.click(enable);
  expect(mock.configure).toHaveBeenCalledWith({ desiredEnabled: true });
  expect(screen.queryByRole("dialog")).toBeNull();
});

it("renders preparing state with download percentage, progress bar, and no action button", async () => {
  mock.state = {
    status: "preparing",
    desiredEnabled: true,
    eligible: true,
    downloadPercent: 64,
    revision: 2,
  };
  const card = await show();
  expect(card.getByText("Downloading sandbox image 64%")).toBeTruthy();
  const progress = card.getByRole("progressbar") as HTMLProgressElement;
  expect(progress.value).toBe(64);
  expect(card.queryByRole("button")).toBeNull();
});

it("renders migrating state with calm copy and no button or dialog", async () => {
  mock.state = {
    status: "migrating",
    desiredEnabled: true,
    eligible: true,
    revision: 3,
  };
  const card = await show();
  expect(
    card.getByText("Updating local sandbox, reconnecting automatically once done")
  ).toBeTruthy();
  expect(card.queryByRole("button")).toBeNull();
  expect(screen.queryByRole("dialog")).toBeNull();
});

it("renders ready state with running indicator, used size, Clear cache, and Disable buttons", async () => {
  mock.state = {
    status: "ready",
    desiredEnabled: true,
    eligible: true,
    usedBytes: 2_300_000_000,
    revision: 4,
  };
  const card = await show();
  expect(card.getByText("Running")).toBeTruthy();
  expect(card.getByText("2.3 GB used")).toBeTruthy();
  const clear = card.getByRole("button", { name: "Clear cache" });
  await userEvent.click(clear);
  expect(mock.clearCache).toHaveBeenCalledTimes(1);
  const disable = card.getByRole("button", { name: "Disable" });
  await userEvent.click(disable);
  expect(mock.configure).toHaveBeenCalledWith({ desiredEnabled: false });
});

it("renders error state with human-readable reason, Retry, and Disable buttons", async () => {
  mock.state = {
    status: "error",
    desiredEnabled: true,
    eligible: true,
    errorReason: "Local virtualization unavailable",
    revision: 5,
  };
  const card = await show();
  expect(card.getByText("Local virtualization unavailable")).toBeTruthy();
  const retry = card.getByRole("button", { name: "Retry" });
  await userEvent.click(retry);
  expect(mock.retry).toHaveBeenCalledTimes(1);
  const disable = card.getByRole("button", { name: "Disable" });
  await userEvent.click(disable);
  expect(mock.configure).toHaveBeenCalledWith({ desiredEnabled: false });
});

it("hides the sandbox card on ineligible desktop hosts", async () => {
  mock.state = {
    status: "disabled",
    desiredEnabled: false,
    eligible: false,
    revision: 1,
  };
  render(<Harness />);
  await act(async () => {});
  expect(screen.queryByRole("region", { name: "Sandbox" })).toBeNull();
});
