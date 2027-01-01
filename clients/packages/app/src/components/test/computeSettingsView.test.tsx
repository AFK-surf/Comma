import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { act, render, screen, within } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { afterEach, beforeEach, expect, it, onTestFinished, vi } from "vitest";
import { initializeCommaI18n, type CommaLocale } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import { computeNodeStateSchema, type ComputeNodeState } from "@comma/native-bridge";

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
  openLogs: vi.fn(),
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
    openLogs: mock.openLogs,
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

it("renders ready state with running indicator, used size, Disable button, and Clear cache in expanded toolbar", async () => {
  mock.state = {
    status: "ready",
    desiredEnabled: true,
    eligible: true,
    usedBytes: 2_300_000_000,
    cacheBytes: 50_000_000,
    revision: 4,
  };
  const card = await show();
  expect(card.getByText("Running")).toBeTruthy();
  expect(card.getByText("2.3 GB used")).toBeTruthy();
  expect(card.queryByRole("button", { name: "Clear cache" })).toBeNull();
  const disable = card.getByRole("button", { name: "Disable" });
  await userEvent.click(disable);
  expect(mock.configure).toHaveBeenCalledWith({ desiredEnabled: false });
  await userEvent.click(card.getByRole("button", { name: "Details" }));
  const clear = card.getByRole("button", { name: "Clear cache" });
  await userEvent.click(clear);
  expect(mock.clearCache).toHaveBeenCalledTimes(1);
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
  expect(card.getByRole("alert").textContent).toBe(
    "Sandbox failed to start, local environment not ready"
  );
  expect(card.queryByText("Local virtualization unavailable")).toBeNull();
  const retry = card.getByRole("button", { name: "Retry" });
  await userEvent.click(retry);
  expect(mock.retry).toHaveBeenCalledTimes(1);
  const disable = card.getByRole("button", { name: "Disable" });
  await userEvent.click(disable);
  expect(mock.configure).toHaveBeenCalledWith({ desiredEnabled: false });
});

const startFailed = "Sandbox failed to start, local environment not ready";
const startFailedZh = "沙箱启动失败，本地环境未就绪";

const localizedView = (locale: CommaLocale) => (
  <CommaI18nProvider locale={locale}>
    <Harness />
  </CommaI18nProvider>
);

it.each([
  ["download_failed", "Failed to download the sandbox image", "沙箱镜像下载失败"],
  ["prepare_failed", "Failed to prepare the local sandbox", "本地沙箱准备失败"],
  [
    "stopped_unexpectedly",
    "The local sandbox stopped unexpectedly",
    "本地沙箱意外停止",
  ],
  ["start_failed", startFailed, startFailedZh],
  ["future_error", startFailed, startFailedZh],
  [undefined, startFailed, startFailedZh],
] as const)(
  "updates the mounted sandbox alert for %s in both languages",
  (errorCode, en, zh) => {
    onTestFinished(() => {
      initializeCommaI18n(["en"]);
    });
    const diagnostic = "Failed to open /private/runtime";
    mock.state = computeNodeStateSchema.parse({
      status: "error",
      desiredEnabled: true,
      eligible: true,
      revision: 5,
      errorCode,
      errorReason: diagnostic,
    });
    const { rerender, container } = render(localizedView("en"));
    const check = (expected: string, previous: string) => {
      const alert = screen.getByRole("alert");
      expect(alert.textContent).toBe(expected);
      expect(within(alert).getByText(expected)).toBeVisible();
      expect(container.textContent).not.toContain(diagnostic);
      expect(container.textContent).not.toContain(previous);
    };
    check(en, zh);
    rerender(localizedView("zh-CN"));
    check(zh, en);
    rerender(localizedView("en"));
    check(en, zh);
  }
);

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

it("shows sandbox observations inside the card and refreshes on expansion", async () => {
  mock.state = {
    ...mock.state,
    status: "ready",
    usedBytes: 1_550_000_000,
    runtimeBytes: 1_000_000_000,
    stateBytes: 500_000_000,
    cacheBytes: 50_000_000,
    cpus: 4,
    memoryBytes: 4 * 1024 ** 3,
    runningSandboxes: 2,
    carrierPid: 42,
    imageCount: 3,
  };
  const card = await show();
  expect(card.queryByText("Disk usage")).toBeNull();
  expect(mock.refresh).not.toHaveBeenCalled();
  const user = userEvent.setup();
  const openBtn = card.getByRole("button", { name: "Details" });
  expect(openBtn).toHaveAttribute("aria-expanded", "false");
  await user.click(openBtn);
  expect(mock.refresh).toHaveBeenCalledTimes(1);
  const closeBtn = card.getByRole("button", { name: "Hide details" });
  expect(closeBtn).toHaveAttribute("aria-expanded", "true");
  expect(card.getByText("Running (2)")).toBeVisible();
  expect(card.getByText("PID 42")).toBeVisible();
  expect(card.getByText("4 vCPU, 4 GB")).toBeVisible();
  expect(card.getByText("1.6 GB / 128 GB")).toBeVisible();
  expect(card.getByText("Runtime 1 GB, data 500 MB, cache 50 MB")).toBeVisible();
  await user.click(card.getByRole("button", { name: "Refresh" }));
  expect(mock.refresh).toHaveBeenCalledTimes(2);
  await user.click(card.getByRole("button", { name: "Open logs" }));
  expect(mock.openLogs).toHaveBeenCalledOnce();
  await user.click(card.getByRole("button", { name: "Clear cache" }));
  expect(mock.clearCache).toHaveBeenCalledOnce();
  await user.click(closeBtn);
  expect(card.queryByText("Disk usage")).toBeNull();
  expect(card.getByRole("button", { name: "Details" })).toHaveAttribute(
    "aria-expanded",
    "false"
  );
  expect(mock.refresh).toHaveBeenCalledTimes(2);
});

it("collapses expanded details when Disable is clicked in ready state", async () => {
  mock.state = {
    ...mock.state,
    status: "ready",
    usedBytes: 1_550_000_000,
    runtimeBytes: 1_000_000_000,
    stateBytes: 500_000_000,
    cacheBytes: 50_000_000,
  };
  const user = userEvent.setup();
  const card = await show();
  await user.click(card.getByRole("button", { name: "Details" }));
  expect(card.getByText("Disk usage")).toBeVisible();
  await user.click(card.getByRole("button", { name: "Disable" }));
  expect(mock.configure).toHaveBeenCalledWith({ desiredEnabled: false });
  expect(card.queryByText("Disk usage")).toBeNull();
  expect(card.getByRole("button", { name: "Details" })).toHaveAttribute(
    "aria-expanded",
    "false"
  );
});

it("collapses expanded details when Retry is clicked in error state", async () => {
  mock.state = {
    ...mock.state,
    status: "error",
    errorReason: "Guest boot failed",
  };
  const user = userEvent.setup();
  const card = await show();
  await user.click(card.getByRole("button", { name: "Details" }));
  expect(card.getByText("Guest boot failed")).toBeVisible();
  await user.click(card.getByRole("button", { name: "Retry" }));
  expect(mock.retry).toHaveBeenCalledTimes(1);
  expect(card.queryByText("Guest boot failed")).toBeNull();
  expect(card.getByRole("button", { name: "Details" })).toHaveAttribute(
    "aria-expanded",
    "false"
  );
});

it("omits disk breakdown when any disk metric is missing", async () => {
  mock.state = {
    ...mock.state,
    status: "ready",
    usedBytes: undefined,
    runtimeBytes: 1_000_000_000,
    stateBytes: undefined,
    cacheBytes: undefined,
  };
  const card = await show();
  await userEvent.setup().click(card.getByRole("button", { name: "Details" }));
  expect(card.getByText("Disk usage")).toBeVisible();
  expect(card.queryByText(/Runtime /)).toBeNull();
});

it("only shows raw error diagnostics when details are expanded", async () => {
  mock.state = {
    ...mock.state,
    status: "error",
    runningSandboxes: 0,
    errorReason: "Sandbox guest fixture stopped",
  };
  const card = await show();
  expect(card.queryByText(mock.state.errorReason!)).toBeNull();
  await userEvent.setup().click(card.getByRole("button", { name: "Details" }));
  expect(card.getByText("Standing by (0)")).toBeVisible();
  expect(card.getByText(mock.state.errorReason!)).toBeVisible();
  expect(card.queryByText("Process")).toBeNull();
  expect(card.getByRole("button", { name: "Clear cache" })).toBeDisabled();
});
