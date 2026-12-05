import type { ComputeValue, ComputeWorkload, DevicesValue } from "@comma/core/contract";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { act, render, screen, waitFor, within } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { beforeEach, expect, it, vi } from "vitest";
import { SettingsCategory } from "../../test/settingsHarness";
import { useDeviceSettingsCategory } from "../devices/useDeviceSettingsCategory";
import {
  createMemoryHistory,
  createRootRoute,
  createRouter,
  RouterProvider,
} from "@tanstack/react-router";

// Settings › Devices' Shells over a scripted core. What the core keeps
// on the device for a creation whose answer was lost, and the request id it
// asks again with, is tested in packages/core/test/compute.test.ts; here the
// page shows that creation, retries it, and acts on the Shell it names.

const workspace = "wsp_compute";

type State = Pick<ComputeValue, "creation" | "accepted"> & {
  workloads: ComputeWorkload[];
};

/** Devices over a core that keeps `state`, answering calls by `answers`. */
async function openCompute(
  state: State,
  answers: Record<string, (params: Record<string, unknown>) => unknown> = {},
  devices: DevicesValue["devices"] = []
) {
  const calls: [string, Record<string, unknown>][] = [];
  const core = createScriptedCore({
    values: (topic): ComputeValue | DevicesValue | undefined =>
      topic.topic === "compute"
        ? {
            workspace,
            projection: {
              environments: [
                {
                  id: "env_compute",
                  desired_state: "ready",
                  observed_state: "ready",
                  can_create: true,
                },
              ],
              workloads: state.workloads,
              next_workload_cursor: null,
            } as ComputeValue["projection"],
            error: false,
            creation: state.creation,
            accepted: state.accepted,
          }
        : topic.topic === "devices"
          ? {
              workspace,
              devices,
              cloud: null,
              hasMore: false,
              loading: false,
              failed: false,
              checks: {},
            }
          : undefined,
    calls: (name, raw) => {
      const params = raw as Record<string, unknown>;
      calls.push([name, params]);
      return answers[name]?.(params) ?? null;
    },
  });
  const user = userEvent.setup();
  const router = createRouter({
    routeTree: createRootRoute({ component: ComputePage }),
    history: createMemoryHistory(),
  });
  await router.load();
  render(core.wrap(<RouterProvider router={router} />));
  await screen.findByLabelText("Settings content");
  return {
    user,
    called: (name: string) => calls.filter(([n]) => n === name).map(([, p]) => p),
    /** The core sends what it keeps now. */
    changed: () => core.changed("compute"),
  };
}

function ComputePage() {
  return <SettingsCategory category={useDeviceSettingsCategory(true)} />;
}

const content = () => within(screen.getByLabelText("Settings content"));
/** A Shell's row in the devices list, by its name. */
const row = (name: string) => content().findByRole("button", { name: `Open ${name}` });
/** The row (or page) whose state reads `text`. */
const status = (text: RegExp) =>
  content()
    .queryAllByRole("button", { name: /^Open / })
    .find((element) => text.test(element.textContent ?? ""));
/** A workload's own page, opened from its row. */
const openWorkload = async (user: ReturnType<typeof userEvent.setup>, name: string) => {
  await user.click(await row(name));
  return content();
};

const shell = (id: string, fields: Partial<ComputeWorkload> = {}): ComputeWorkload =>
  ({
    id,
    environment_id: "env_compute",
    kind: "shell",
    desired_state: "ready",
    observed_state: "pending",
    ...fields,
  }) as ComputeWorkload;

beforeEach(() => {
  installNativeBridgeMock({ platform: "web" });
  localStorage.setItem("comma.activeWorkspaceId", workspace);
});

it("keeps Create Shell out of Add device More options", async () => {
  const t = await openCompute({ workloads: [], creation: null, accepted: null });
  await t.user.click(await content().findByRole("button", { name: "Add device" }));
  const dialog = within(screen.getByRole("dialog", { name: "Add device" }));
  await t.user.click(dialog.getByRole("button", { name: "More options" }));
  expect(dialog.queryByRole("button", { name: "Create Shell" })).toBeNull();
  expect(
    screen
      .getByRole("dialog", { name: "Add device" })
      .querySelector('[data-slot="add-shell"]')
  ).toBeNull();
});

it("shows a creation whose answer was lost, retries it, and surfaces any workload needing attention", async () => {
  // The core kept the creation on the device: its answer never came.
  const state: State = {
    workloads: [],
    creation: { requestId: "req-1", environmentId: "env_compute", name: "First Shell" },
    accepted: null,
  };
  const t = await openCompute(state, {
    "compute.create": () => {
      state.creation = null;
      state.workloads = [
        shell("workload_shell_1", {
          phase: "action_required",
          problem: { code: "host_unreachable", retryable: true },
          actions: { rename: true, delete: true, retry: true },
        }),
      ];
      t.changed();
    },
  });
  expect(
    await content().findByText("Creation result is not yet confirmed")
  ).toBeInTheDocument();
  await t.user.click(content().getByRole("button", { name: "Retry this creation" }));
  // The retry asks for the same Shell; the core reuses its request.
  expect(t.called("compute.create")).toEqual([
    { workspace, environment: "env_compute", name: "First Shell" },
  ]);
  expect(await row("Shell _shell_1")).toBeVisible();

  // Once the Shell settles to ready, it stays out of the normal Devices list.
  state.workloads = [
    shell("workload_shell_1", {
      phase: "ready",
      observed_state: "ready",
      desired_state: "ready",
      problem: null,
    }),
  ];
  t.changed();
  await waitFor(() =>
    expect(content().queryByRole("button", { name: "Open Shell _shell_1" })).toBeNull()
  );
});

/** Two Shells needing user attention, each with its revision and generation. */
const namedShells = () =>
  ["A", "B"].map((name) =>
    shell(`shell_${name}`, {
      name: `Shell ${name}`,
      observed_state: "failed",
      phase: "action_required",
      revision: 1,
      generation: 1,
      location: { provider: "agent_vmm", registration_id: "remote-registration" },
      actions: { rename: true, delete: true },
      problem: { code: "host_unreachable", retryable: false },
      deletion: null,
    } as Partial<ComputeWorkload>)
  ) as [ComputeWorkload, ComputeWorkload];

it("returns the focus to a workload's Rename when a rename opened from the keyboard is escaped", async () => {
  const [a] = namedShells();
  const t = await openCompute(
    { workloads: [a], creation: null, accepted: null },
    { "compute.workload": () => a }
  );
  const page = await openWorkload(t.user, "Shell A");
  const rename = page.getByRole("button", { name: "Rename" });
  rename.focus();
  await t.user.keyboard("{Enter}");
  await waitFor(() =>
    expect(screen.getByRole("textbox", { name: "Name" })).toHaveFocus()
  );
  // Focus moving into the dialog has React Aria check, on the next animation frame, that focus stayed inside the
  // settings page's focus scope. A person presses Escape after that frame.
  await act(() => vi.advanceTimersToNextFrame());
  await t.user.keyboard("{Escape}");
  await waitFor(() =>
    expect(screen.queryByRole("dialog", { name: "Rename" })).toBeNull()
  );
  await waitFor(() =>
    expect(content().getByRole("button", { name: "Rename" })).toHaveFocus()
  );
});

it("freezes the deletion target across a late detail read and keeps the adjacent workload", async () => {
  const [a, b] = namedShells();
  const state: State = { workloads: [a, b], creation: null, accepted: null };
  let releaseDetail!: () => void;
  const detail = new Promise<void>((resolve) => (releaseDetail = resolve));
  const t = await openCompute(state, {
    // Shell B's detail read answers late.
    "compute.workload": async (params) => {
      if (params.id === "shell_B") await detail;
      return state.workloads.find((w) => w.id === params.id);
    },
    "compute.rename": (params) => {
      state.workloads = state.workloads.map((w) =>
        w.id === params.id ? { ...w, name: params.name as string, revision: 2 } : w
      );
      t.changed();
      return state.workloads[0];
    },
    "compute.delete": (params) => {
      const deleting = {
        ...state.workloads.find((w) => w.id === params.id)!,
        deletion: { phase: "cleaning", request_id: "del-1" },
        desired_state: "draining",
        phase: "deleting",
        revision: 3,
      } as ComputeWorkload;
      state.workloads = state.workloads.map((w) => (w.id === params.id ? deleting : w));
      t.changed();
      return deleting;
    },
  });

  let page = await openWorkload(t.user, "Shell A");
  await t.user.click(page.getByRole("button", { name: "Rename" }));
  const nameField = screen.getByRole("textbox", { name: "Name" });
  await t.user.clear(nameField);
  await t.user.paste("Named Shell A");
  await t.user.click(screen.getByRole("button", { name: "Save name" }));
  // Saved: the page names it so, and so does the list.
  await waitFor(() =>
    expect(screen.queryByRole("dialog", { name: "Rename" })).toBeNull()
  );
  expect(content().getByRole("heading", { level: 1 })).toHaveTextContent(
    "Named Shell A"
  );
  await t.user.click(content().getByRole("button", { name: "Devices" }));
  expect(await row("Named Shell A")).toBeInTheDocument();
  expect(t.called("compute.rename")).toEqual([
    { workspace, id: "shell_A", name: "Named Shell A" },
  ]);

  // Shell B's detail read is still out when the reader returns and deletes A.
  await openWorkload(t.user, "Shell B");
  await t.user.click(content().getByRole("button", { name: "Devices" }));
  page = await openWorkload(t.user, "Named Shell A");
  await t.user.click(page.getByRole("button", { name: "Delete Shell" }));
  releaseDetail();
  const dialog = await screen.findByRole("dialog", { name: "Delete Named Shell A" });
  await waitFor(() => expect(dialog).toHaveTextContent("Named Shell A"));
  await t.user.click(within(dialog).getByRole("button", { name: "Delete" }));
  expect(t.called("compute.delete")).toEqual([
    { workspace, id: "shell_A", generation: 1, confirmLegacy: true },
  ]);
  expect(state.workloads[1]!.deletion).toBeNull();
  await waitFor(() =>
    expect(screen.queryByRole("dialog", { name: "Delete Named Shell A" })).toBeNull()
  );
  await t.user.click(content().getByRole("button", { name: "Devices" }));
  await waitFor(() => expect(status(/Deleting/)).toBeDefined());
});

it("names the deletion of a retired External Worker Workload without calling it a Shell", async () => {
  const [retired] = namedShells();
  const state: State = {
    workloads: [
      {
        ...retired,
        id: "worker_A",
        name: "Worker A",
        kind: "external_worker",
        observed_state: "ready",
        phase: "ready",
        problem: null,
      },
    ],
    creation: null,
    accepted: null,
  };
  const t = await openCompute(state, {
    "compute.workload": (params) => state.workloads.find((w) => w.id === params.id),
  });

  const page = await openWorkload(t.user, "Worker A");
  expect(page.queryByRole("button", { name: "Delete Shell" })).toBeNull();
  expect(page.queryByRole("button", { name: "Check status" })).toBeNull();
  expect(page.queryByRole("button", { name: "Advanced" })).toBeNull();
  await t.user.click(page.getByRole("button", { name: "Delete workload" }));
  const dialog = await screen.findByRole("dialog", { name: "Delete Worker A" });
  expect(dialog).not.toHaveTextContent("Shell");
  await t.user.click(within(dialog).getByRole("button", { name: "Delete" }));
  expect(t.called("compute.delete")).toEqual([
    { workspace, id: "worker_A", generation: 1, confirmLegacy: true },
  ]);
});

it("identifies a known device in deletion confirmation and omits unavailable location", async () => {
  const [onMac, elsewhere] = namedShells();
  const state: State = {
    workloads: [
      { ...onMac, location: { provider: "agent_vmm", device_id: "dev_studio" } },
      { ...elsewhere, location: null } as unknown as ComputeWorkload,
    ],
    creation: null,
    accepted: null,
  };
  const t = await openCompute(
    state,
    { "compute.workload": (params) => state.workloads.find((w) => w.id === params.id) },
    [{ device_id: "dev_studio", name: "Studio Mac" } as DevicesValue["devices"][number]]
  );
  const remove = async (name: string) => {
    const page = await openWorkload(t.user, name);
    await t.user.click(page.getByRole("button", { name: "Delete Shell" }));
    return screen.findByRole("dialog", { name: `Delete ${name}` });
  };
  const known = await remove("Shell A");
  expect(known).toHaveTextContent("Location: Studio Mac.");
  expect(known).not.toHaveTextContent("The execution node name is unavailable.");
  await t.user.click(within(known).getByRole("button", { name: "Cancel" }));
  await t.user.click(content().getByRole("button", { name: "Devices" }));
  const unknown = await remove("Shell B");
  expect(unknown).not.toHaveTextContent("Location:");
  expect(unknown).not.toHaveTextContent("The execution node name is unavailable.");
});

it("hides healthy shell and service workloads while surfacing device names on retryable workloads", async () => {
  const readyShell = shell("sh_ready", {
    name: "Default Shell",
    observed_state: "ready",
    phase: "ready",
    generation: 1,
    location: {
      provider: "agent_vmm",
      registration_id: "reg",
      device_id: "dev_studio",
    },
    actions: { rename: true, delete: true, retry: false },
    problem: null,
  });
  const idleService = shell("svc_idle", {
    name: "Service",
    kind: "service",
    observed_state: "pending",
    phase: "waiting_connection",
    generation: 1,
    location: {
      provider: "agent_vmm",
      registration_id: "reg",
    },
    actions: { rename: false, delete: false, retry: false },
    problem: null,
  });
  const brokenService = shell("svc_broken", {
    name: "Broken Service",
    kind: "service",
    observed_state: "failed",
    phase: "action_required",
    generation: 2,
    location: {
      provider: "agent_vmm",
      registration_id: "reg",
      device_id: "dev_studio",
    },
    actions: { rename: false, delete: false, retry: true },
    problem: { code: "host_unreachable", retryable: true },
  });
  const t = await openCompute(
    {
      workloads: [readyShell, idleService, brokenService],
      creation: null,
      accepted: null,
    },
    {
      "compute.workload": (params) =>
        [readyShell, idleService, brokenService].find((w) => w.id === params.id),
    },
    [{ device_id: "dev_studio", name: "Studio Mac" } as DevicesValue["devices"][number]]
  );
  expect(content().queryByRole("button", { name: "Open Default Shell" })).toBeNull();
  expect(content().queryByRole("button", { name: "Open Service" })).toBeNull();
  const listedBroken = await row("Broken Service");
  expect(listedBroken).toHaveTextContent("Cannot reach this device");

  const page = await openWorkload(t.user, "Broken Service");
  expect(page.getByText(/Studio Mac/)).toBeInTheDocument();
  expect(page.queryByRole("button", { name: "Check status" })).toBeNull();
  expect(page.queryByRole("button", { name: "Advanced" })).toBeNull();
  expect(page.getByRole("button", { name: "Retry preparation" })).toBeEnabled();
});

it("names actionable workload problems and offers Retry only where the server allows it", async () => {
  const reasons = {
    capacity_unavailable: "The device does not have enough space or resources",
    image_unavailable: "Cannot prepare the runtime image",
    runtime_instance_changed: "Reconnecting to the workload after a restart",
    host_unreachable: "Cannot reach this device",
    other: "Not ready yet",
  } as const;
  const workloads = Object.keys(reasons).map((code, index) =>
    shell(`w_${code}`, {
      name: `W ${code}`,
      phase: "action_required",
      generation: 3,
      location: { provider: "agent_vmm" },
      problem: {
        code: code as keyof typeof reasons,
        // "other" also needs action, but its business owner recovers it.
        retryable: index !== 0 && code !== "other",
      },
      actions: { rename: true, delete: false, retry: index === 0 },
    })
  );
  const t = await openCompute(
    { workloads, creation: null, accepted: null },
    {
      "compute.retry": (params) => workloads.find((w) => w.id === params.id),
      "compute.workload": (params) => workloads.find((w) => w.id === params.id),
    }
  );
  for (const [code, reason] of Object.entries(reasons))
    expect(await row(`W ${code}`)).toHaveTextContent(reason);
  // Only the Workload the server lets a member retry offers it, on its page.
  for (const code of Object.keys(reasons)) {
    const page = await openWorkload(t.user, `W ${code}`);
    expect(page.queryAllByRole("button", { name: "Retry preparation" })).toHaveLength(
      code === "capacity_unavailable" ? 1 : 0
    );
    if (code === "capacity_unavailable")
      await t.user.click(page.getByRole("button", { name: "Retry preparation" }));
    await t.user.click(content().getByRole("button", { name: "Devices" }));
  }
  expect(t.called("compute.retry")).toEqual([
    { workspace, id: "w_capacity_unavailable", generation: 3 },
  ]);
});
