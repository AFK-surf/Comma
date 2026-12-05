import { act, render, screen, waitFor, within } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import {
  type ComputeNodeState,
  type HostMaintenanceState,
  type LocalComputeOverview,
} from "@comma/native-bridge";

// The local compute card over a scripted node owner and maintenance owner.

const mock = vi.hoisted(() => ({
  state: {} as ComputeNodeState,
  host: {} as HostMaintenanceState,
  canManage: true,
  projectionMissing: false,
  observationPaused: false,
  rows: [] as Record<string, unknown>[],
  disk: undefined as LocalComputeOverview["disk"] | undefined,
  maintain: vi.fn(),
  read: vi.fn(),
  resume: vi.fn(),
  abandon: vi.fn(),
  refresh: vi.fn(),
  workloadRefresh: vi.fn(),
  configure: vi.fn(),
  remove: vi.fn(),
  reset: vi.fn(),
  continue: vi.fn(),
  dispose: vi.fn(),
  environments: [] as LocalComputeOverview["environments"],
  disposal: undefined as LocalComputeOverview["disposal"],
}));
vi.mock("@comma/native-bridge", async (original) => ({
  ...(await original<object>()),
  getNativeBridge: () => bridge,
}));
vi.mock("../activeWorkspace", () => ({
  useActiveWorkspaceId: () => "workspace",
}));
vi.mock("../useComputeNode", async (original) => ({
  ...(await original<object>()),
  useComputeNode: () => ({
    available: true,
    pending: false,
    state: mock.state,
    refresh: mock.refresh,
    abandon: mock.abandon,
    configure: mock.configure,
    remove: mock.remove,
    continue: mock.continue,
    drain: vi.fn(),
    reauthorize: vi.fn(),
    resetLocalRecord: mock.reset,
  }),
}));
vi.mock("../useComputeWorkloadsSection", () => ({
  useComputeWorkloadsSection: () => ({
    workspaceName: "Workspace A",
    close: vi.fn(),
    canManage: mock.projectionMissing ? false : mock.canManage,
    projection: mock.projectionMissing
      ? undefined
      : { environments: [], workloads: mock.rows, can_manage: mock.canManage },
    error: mock.projectionMissing ? "Could not refresh workloads" : "",
    rows: mock.rows,
    observationPaused: mock.observationPaused,
    pending: false,
    refresh: mock.workloadRefresh,
    openCreate: vi.fn(),
    workloadLabel: (item: { name?: string; id: string }) => item.name ?? item.id,
    stateLabel: (item: { phase?: string }) =>
      item.phase === "starting" ? "Preparing" : "Ready to use",
    location: () => "Own device",
    problemReason: () => undefined,
    needsRetry: () => false,
    openWorkload: vi.fn(),
    openDialog: vi.fn(),
    deleteLabel: () => "Delete",
  }),
}));
vi.mock("../useComputeRecoverySection", () => ({
  useComputeRecoverySection: () => ({}),
}));
const installed: HostMaintenanceState = {
  installation: "installed",
  selectedReleaseId: "release",
  updateAvailable: false,
};
const failedRequest = "aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa";
const bridge = {
  platform: "electron",
  os: "macos",
  computeNode: {
    state: { subscribe: () => () => {} },
    hostMaintenanceState: mock.read,
    maintainHost: mock.maintain,
    resumeHostMaintenance: mock.resume,
    localOverview: async () => ({
      availability: "available",
      environments: mock.environments,
      ...(mock.disk ? { disk: mock.disk, collectedAt: "2026-10-05T13:00:00Z" } : {}),
      ...(mock.disposal ? { disposal: mock.disposal } : {}),
    }),
    disposeLocal: mock.dispose,
  },
};
import { useComputeSettingsController } from "../useComputeSettingsController";
import { ComputeSettingsView } from "../ComputeSettingsView";

function Harness() {
  const controller = useComputeSettingsController(true, true);
  return (
    <>
      <ComputeSettingsView controller={controller} />
      {controller.nodeOverlay}
    </>
  );
}

async function show() {
  render(<Harness />);
  await act(async () => {});
  return within(screen.getByRole("region", { name: "Sandbox" }));
}

beforeEach(() => {
  bridge.os = "macos";
  mock.environments = [
    {
      key: "local-env",
      label: "env-a",
      origin: "local",
      state: "vm_stopped",
      canDisposeLocal: true,
      canReadWorkloads: false,
      canOperate: false,
    },
  ];
  mock.canManage = true;
  mock.projectionMissing = false;
  mock.observationPaused = false;
  mock.rows = [];
  mock.disk = undefined;
  mock.disposal = undefined;
  mock.host = installed;
  mock.state = {
    status: "action_required",
    confirmationId: "session-a",
    desiredEnabled: true,
    observationFresh: true,
    bindingWorkspaceId: "workspace",
    bindingRegistrationId: "operation-1",
    bindingRevision: 3,
    revision: 3,
    eligibility: { eligible: true },
    observed: {
      host: "ready",
      connector: "degraded",
      readability: "readable",
      salix: "degraded",
    },
    facets: {
      connection: "disconnected",
      admission: "closed",
      installationHealth: "healthy",
      runtimeReadiness: "unavailable",
      workActivity: "idle",
    },
  };
  mock.refresh.mockImplementation(async () => mock.state);
  mock.configure.mockImplementation(async () => mock.state);
  mock.remove.mockImplementation(async () => mock.state);
  mock.reset.mockImplementation(async () => mock.state);
  mock.maintain.mockResolvedValue(installed);
  mock.read.mockImplementation(async () => mock.host);
  mock.abandon.mockResolvedValue(undefined);
});
afterEach(() => {
  vi.clearAllMocks();
});

it("reopens a failed remove with one reason and continues the original action", async () => {
  mock.state = {
    ...mock.state,
    problem: "removal_failed",
    primaryAction: "continue",
    currentRequest: { requestId: "remove-1", kind: "remove" },
  };
  const card = await show();
  expect(card.getAllByText(/Disconnect did not finish/i)).toHaveLength(1);
  await userEvent.click(card.getByRole("button", { name: "Continue removal" }));
  expect(mock.continue).toHaveBeenCalledTimes(1);
  expect(mock.configure).not.toHaveBeenCalled();
});

it("keeps the primary sandbox action available when cloud workloads fail to load", async () => {
  mock.projectionMissing = true;
  mock.state = {
    ...mock.state,
    problem: "continuation_paused",
    primaryAction: "continue",
    currentRequest: { requestId: "setup-1", kind: "configure" },
  };
  const card = await show();
  const button = card.getByRole("button", { name: "Continue enabling" });
  await userEvent.click(button);
  expect(mock.continue).toHaveBeenCalledTimes(1);
});

it("shows ready status and disk usage on the sandbox row when ready", async () => {
  mock.state = { ...mock.state, status: "ready", desiredEnabled: true };
  mock.disk = {
    usedBytes: "1503238554",
    capacityBytes: "68719476736",
    importReservationBytes: "0",
  };
  const card = await show();
  expect(card.getByText(/Ready, 1\.4 GiB used/)).toBeTruthy();
});

it("shows storage and maintenance sections in Sandbox storage & maintenance", async () => {
  mock.host = {
    ...installed,
    operation: {
      requestId: failedRequest,
      action: "update",
      dataPolicy: "preserve",
      phase: "installing",
      outcome: "pending",
    },
  };
  await show();
  await userEvent.click(
    screen.getByRole("button", { name: "Sandbox storage & maintenance" })
  );
  expect(screen.getByRole("heading", { name: "Storage" })).toBeTruthy();
  expect(screen.getByRole("heading", { name: "Maintenance & recovery" })).toBeTruthy();
  expect(screen.getByText("Updating sandbox components…")).toBeTruthy();
  expect(screen.getByRole("button", { name: "Continue maintenance" })).toBeTruthy();
});

it("confirms repair in Settings and dispatches reset and uninstall directly to Main", async () => {
  await show();
  await userEvent.click(
    screen.getByRole("button", { name: "Sandbox storage & maintenance" })
  );

  // 1. Restart & repair
  await userEvent.click(screen.getByRole("button", { name: "Restart & repair…" }));
  expect(mock.maintain).not.toHaveBeenCalled();
  const repairDialog = screen.getByRole("dialog");
  await userEvent.click(
    within(repairDialog).getByRole("button", { name: "Restart and repair" })
  );
  await waitFor(() =>
    expect(mock.maintain).toHaveBeenCalledWith({
      action: "reinstall",
      dataPolicy: "preserve",
    })
  );
  await waitFor(() =>
    expect(
      screen
        .getByRole("button", { name: "Reset environment…" })
        .hasAttribute("disabled")
    ).toBe(false)
  );

  mock.maintain.mockClear();
  await userEvent.click(screen.getByRole("button", { name: "Reset environment…" }));
  expect(screen.queryByRole("dialog")).toBeNull();
  await waitFor(() =>
    expect(mock.maintain).toHaveBeenCalledWith({
      action: "reinstall",
      dataPolicy: "reset",
    })
  );
  await waitFor(() =>
    expect(
      screen.getByRole("button", { name: "Uninstall…" }).hasAttribute("disabled")
    ).toBe(false)
  );

  mock.maintain.mockClear();
  await userEvent.click(screen.getByRole("button", { name: "Uninstall…" }));
  expect(screen.queryByRole("dialog")).toBeNull();
  await waitFor(() =>
    expect(mock.maintain).toHaveBeenCalledWith({
      action: "uninstall",
      dataPolicy: "reset",
    })
  );
});

it("shows installed and target version in Diagnostic details", async () => {
  mock.host = {
    installation: "installed",
    installedReleaseId: "operator-release",
    updateAvailable: false,
  };
  await show();
  await userEvent.click(
    screen.getByRole("button", { name: "Sandbox storage & maintenance" })
  );
  await userEvent.click(screen.getByText("Diagnostic details"));
  expect(screen.getByText("operator-release")).toBeTruthy();
  expect(screen.getByText("Version unknown")).toBeTruthy();
});

it("refreshes a ready workload projection only when native binding or operation facts change", async () => {
  mock.state = { ...mock.state, status: "ready", desiredEnabled: true };
  const view = render(<Harness />);
  await act(async () => {});
  const reads = mock.workloadRefresh.mock.calls.length;
  mock.state = { ...mock.state, revision: 4, bindingRevision: 4 };
  view.rerender(<Harness />);
  await act(async () => {});
  expect(mock.workloadRefresh).toHaveBeenCalledTimes(reads);
  mock.state = {
    ...mock.state,
    bindingRegistrationId: undefined,
    bindingWorkspaceId: undefined,
    desiredEnabled: false,
  };
  view.rerender(<Harness />);
  await act(async () => {});
  expect(mock.workloadRefresh).toHaveBeenCalledTimes(reads + 1);
  mock.state = {
    ...mock.state,
    desiredEnabled: true,
    bindingWorkspaceId: "workspace",
    bindingRegistrationId: "new-registration",
    operation: { requestId: "enable-new", kind: "configure", outcome: "pending" },
  };
  view.rerender(<Harness />);
  await act(async () => {});
  expect(mock.workloadRefresh).toHaveBeenCalledTimes(reads + 2);
  mock.state = {
    ...mock.state,
    operation: { ...mock.state.operation!, outcome: "succeeded" },
  };
  view.rerender(<Harness />);
  await act(async () => {});
  expect(mock.workloadRefresh).toHaveBeenCalledTimes(reads + 3);
  mock.state = {
    ...mock.state,
    facets: { ...mock.state.facets, workActivity: "active" },
  };
  view.rerender(<Harness />);
  await act(async () => {});
  expect(mock.workloadRefresh).toHaveBeenCalledTimes(reads + 4);
  act(() => window.dispatchEvent(new Event("focus")));
  await act(async () => {});
  expect(mock.workloadRefresh).toHaveBeenCalledTimes(reads + 5);
});

/** The spinner on the visible workload row in the devices list, if it spins. */
const spinner = () =>
  screen
    .getByRole("button", { name: /^Open Worker A/ })
    .querySelector('output[aria-busy="true"]');

it("stops spinning a starting workload row when background observation is paused", async () => {
  mock.state = { ...mock.state, status: "ready", desiredEnabled: true };
  mock.rows = [
    {
      id: "w_worker",
      environment_id: "env",
      kind: "external_worker",
      name: "Worker A",
      desired_state: "ready",
      observed_state: "pending",
      phase: "starting",
      generation: 1,
      revision: 1,
    },
  ];
  const view = render(<Harness />);
  await act(async () => {});
  // The visible workload row in the devices list spins while it starts.
  expect(spinner()).not.toBeNull();

  mock.observationPaused = true;
  view.rerender(<Harness />);
  await act(async () => {});
  expect(screen.getByRole("button", { name: "Continue checking" })).toBeTruthy();
  expect(spinner()).toBeNull();
  expect(screen.getByRole("button", { name: /^Open Worker A/ })).toHaveTextContent(
    "Preparing"
  );
});

it("hides healthy shell and service workloads while keeping recovery workloads and minimal maintenance", async () => {
  mock.state = { ...mock.state, status: "ready", desiredEnabled: true };
  mock.rows = [
    {
      id: "w_service_idle",
      environment_id: "env",
      kind: "service",
      name: "Service",
      desired_state: "ready",
      observed_state: "pending",
      phase: "waiting_connection",
      generation: 1,
      revision: 1,
      actions: { rename: false, delete: false, retry: false },
    },
    {
      id: "w_shell_ready",
      environment_id: "env",
      kind: "shell",
      name: "Default Shell",
      desired_state: "ready",
      observed_state: "ready",
      phase: "ready",
      generation: 1,
      revision: 1,
      actions: { rename: true, delete: true, retry: false },
    },
    {
      id: "w_shell_broken",
      environment_id: "env",
      kind: "shell",
      name: "Broken Shell",
      desired_state: "ready",
      observed_state: "failed",
      phase: "action_required",
      generation: 1,
      revision: 1,
      actions: { rename: true, delete: true, retry: true },
    },
  ];
  await show();
  expect(screen.queryByRole("button", { name: /^Open Service/ })).toBeNull();
  expect(screen.queryByRole("button", { name: /^Open Default Shell/ })).toBeNull();
  expect(screen.getByRole("button", { name: /^Open Broken Shell/ })).toBeTruthy();
  expect(screen.queryByRole("button", { name: "Pause sandbox…" })).toBeNull();
  expect(screen.queryByRole("button", { name: "New Shell" })).toBeNull();

  await userEvent.click(
    screen.getByRole("button", { name: "Sandbox storage & maintenance" })
  );
  expect(screen.getByRole("button", { name: "Uninstall…" })).toBeEnabled();
  expect(screen.queryByRole("button", { name: "Restart & repair…" })).toBeNull();
  expect(screen.queryByRole("button", { name: "Reset environment…" })).toBeNull();
  expect(screen.queryByRole("button", { name: "Force wipe & reinstall" })).toBeNull();
  expect(screen.queryByText("Diagnostic details")).toBeNull();
});

/** Agent VMM after the person uninstalled it, keeping its data; Main kept the node's saved setup. */
function uninstall() {
  mock.host = {
    installation: "not_installed",
    selectedReleaseId: "release",
    updateAvailable: false,
    operation: {
      requestId: failedRequest,
      action: "uninstall",
      dataPolicy: "preserve",
      phase: "completed",
      outcome: "succeeded",
    },
  };
  mock.state = {
    ...mock.state,
    problem: "host_uninstalled",
    primaryAction: "update_host",
    currentRequest: { requestId: "claim-1", kind: "configure" },
    observed: { ...mock.state.observed, host: "absent", connector: "absent" },
    facets: { ...mock.state.facets, installationHealth: "absent" },
  };
}

it("shows an uninstalled Agent VMM as a neutral row whose one action reinstalls it", async () => {
  uninstall();
  const card = await show();
  const reason = card.getByText("Agent VMM is uninstalled");
  expect(reason.getAttribute("data-attention")).toBeNull();
  const reinstall = card.getByRole("button", { name: "Keep data and reinstall" });
  expect(card.queryByRole("button", { name: "Check status" })).toBeNull();
  await userEvent.click(reinstall);
  expect(mock.maintain).toHaveBeenCalledWith({
    action: "reinstall",
    dataPolicy: "preserve",
  });
});

it("shows one disk line while Agent VMM is uninstalled", async () => {
  uninstall();
  mock.disposal = { requestId: failedRequest, outcome: "unknown" };
  await show();
  await userEvent.click(
    screen.getByRole("button", { name: "Sandbox storage & maintenance" })
  );
  expect(
    screen.getAllByText("Reinstall Agent VMM to see data disk usage.")
  ).toHaveLength(1);
  expect(screen.getByRole("button", { name: "Keep data and reinstall" })).toBeTruthy();
});

it("says once that disk usage is unavailable when an installed Agent VMM gives no sample", async () => {
  await show();
  await userEvent.click(
    screen.getByRole("button", { name: "Sandbox storage & maintenance" })
  );
  expect(screen.getAllByText("Data disk usage is unavailable.")).toHaveLength(1);
});

it("reads the local maintenance record again when Check status is selected", async () => {
  mock.host = { ...installed, recordUnreadable: true };
  const card = await show();
  expect(card.getByText(/Cannot read the maintenance record/)).toBeTruthy();
  const reads = mock.read.mock.calls.length;
  mock.host = installed;
  await userEvent.click(card.getByRole("button", { name: "Check status" }));
  expect(mock.refresh).toHaveBeenCalled();
  expect(mock.read.mock.calls.length).toBeGreaterThan(reads);
  expect(card.queryByText(/Cannot read the maintenance record/)).toBeNull();
});

it("shows a failed request as preparing while Continue maintenance is submitted", async () => {
  const failed = {
    requestId: failedRequest,
    action: "reinstall" as const,
    dataPolicy: "preserve" as const,
    phase: "failed" as const,
    failedPhase: "installing" as const,
    outcome: "failed" as const,
  };
  mock.host = { ...installed, operation: failed };
  let finish!: (state: HostMaintenanceState) => void;
  mock.resume.mockImplementation(
    () =>
      new Promise((resolve) => {
        finish = resolve;
      })
  );
  const card = await show();
  expect(card.getByText(/Comma could not install the components/)).toBeTruthy();
  await userEvent.click(card.getByRole("button", { name: "Continue maintenance" }));
  expect(mock.resume).toHaveBeenCalledWith({ requestId: failedRequest });
  expect(card.getByText("Preparing maintenance")).toBeTruthy();
  expect(card.queryByText(/Comma could not install the components/)).toBeNull();
  expect(card.queryByRole("button", { name: "Continue maintenance" })).toBeNull();
  await act(async () => finish({ ...installed, operation: failed }));
});

it.each([true, false])(
  "shows the failed maintenance exits with canResume=%s",
  async (canResume) => {
    mock.host = {
      ...installed,
      operation: {
        requestId: failedRequest,
        action: "reinstall",
        dataPolicy: "preserve",
        phase: "failed",
        failedPhase: "preparing",
        outcome: "failed",
        canResume,
      },
    };
    await show();
    await userEvent.click(
      screen.getByRole("button", { name: "Sandbox storage & maintenance" })
    );
    expect(!!screen.queryByRole("button", { name: "Continue maintenance" })).toBe(
      canResume
    );
    expect(!!screen.queryByText(/Select Continue maintenance to try again/)).toBe(
      canResume
    );
    expect(screen.queryByRole("button", { name: "Restart & repair…" })).toBeNull();
    expect(screen.getByRole("button", { name: "Uninstall…" })).toBeEnabled();
    await userEvent.click(screen.getByRole("button", { name: "Reset environment…" }));
    expect(mock.maintain).toHaveBeenCalledExactlyOnceWith({
      action: "reinstall",
      dataPolicy: "reset",
    });
  }
);

it.each(["maintenance_rejected", "outcome_unknown"] as const)(
  "offers the same force recovery on the device and in settings when Main reports %s",
  async (failureCode) => {
    mock.host = {
      ...installed,
      forceRecoveryRecommended: true,
      operation: {
        requestId: failedRequest,
        action: "reinstall",
        dataPolicy: "reset",
        phase: "failed",
        failedPhase: "preparing",
        outcome: "failed",
        failureCode,
      },
    };
    mock.maintain.mockResolvedValue(mock.host);
    const card = await show();
    expect(card.getByText("The regular reset could not continue.")).toBeTruthy();
    await userEvent.click(card.getByRole("button", { name: "Force wipe & reinstall" }));
    expect(mock.maintain).toHaveBeenCalledExactlyOnceWith({
      action: "reinstall",
      dataPolicy: "reset",
      force: true,
    });
    expect(screen.queryByRole("dialog")).toBeNull();
    await userEvent.click(
      screen.getByRole("button", { name: "Sandbox storage & maintenance" })
    );
    expect(screen.getByText("The regular reset could not continue.")).toBeTruthy();
    expect(screen.getByRole("button", { name: "Continue maintenance" })).toBeEnabled();
    await userEvent.click(
      screen.getByRole("button", { name: "Force wipe & reinstall" })
    );
    expect(mock.maintain).toHaveBeenCalledTimes(2);
    expect(screen.queryByRole("dialog")).toBeNull();
  }
);

it("reports a damaged record on both surfaces even with a historical success", async () => {
  mock.state = { ...mock.state, status: "ready" };
  mock.host = {
    ...installed,
    recordUnreadable: true,
    operation: {
      requestId: failedRequest,
      action: "reinstall",
      dataPolicy: "preserve",
      phase: "completed",
      outcome: "succeeded",
      canResume: false,
    },
  };
  const card = await show();
  expect(card.getByText(/Cannot read the maintenance record/)).toBeTruthy();
  expect(card.getByRole("button", { name: "Check status" })).toBeEnabled();
  expect(card.queryByRole("button", { name: "Force wipe & reinstall" })).toBeNull();
  await userEvent.click(
    screen.getByRole("button", { name: "Sandbox storage & maintenance" })
  );
  expect(screen.getByText(/confirm a reset, uninstall, or force wipe/)).toBeTruthy();
  expect(screen.getByRole("button", { name: "Force wipe & reinstall" })).toBeEnabled();
});

it("allows force for an external pending receipt and prevents duplicate local submissions", async () => {
  mock.host = {
    ...installed,
    operation: {
      requestId: failedRequest,
      action: "reinstall",
      dataPolicy: "reset",
      phase: "installing",
      outcome: "pending",
      canResume: false,
    },
  };
  let resolve!: (state: HostMaintenanceState) => void;
  mock.maintain.mockImplementation(
    () =>
      new Promise((done) => {
        resolve = done;
      })
  );
  await show();
  await userEvent.click(
    screen.getByRole("button", { name: "Sandbox storage & maintenance" })
  );
  expect(screen.queryByRole("button", { name: "Continue maintenance" })).toBeNull();
  const force = screen.getByRole("button", { name: "Force wipe & reinstall" });
  expect(force).toBeEnabled();
  await userEvent.click(force);
  expect(force).toBeDisabled();
  await userEvent.click(force);
  expect(mock.maintain).toHaveBeenCalledExactlyOnceWith({
    action: "reinstall",
    dataPolicy: "reset",
    force: true,
  });
  await act(async () => resolve(mock.host));
  expect(force).toBeEnabled();
});

it("hides force recovery off macOS", async () => {
  bridge.os = "linux";
  await show();
  await userEvent.click(
    screen.getByRole("button", { name: "Sandbox storage & maintenance" })
  );
  expect(screen.queryByRole("button", { name: "Force wipe & reinstall" })).toBeNull();
});
