import { act, cleanup, render, screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { ReactNode } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { AlwaysOnSandboxesPage } from "../src/AlwaysOnSandboxesPage";
import { TaskKeepaliveSection } from "../src/TaskKeepaliveSection";
import { createBftApi, type BftTaskKeepalive } from "../src/api";
import { ApiContext } from "../src/resource";

const org = "acme-robotics";
const expires = "2099-12-11T15:30:00Z";
const status: BftTaskKeepalive = {
  has_sandbox: true,
  eligible: true,
  keepalive_until: null,
  can_manage: true,
  quota: { limit: 4, occupied: 2 },
};

const taskPath =
  "/dashboard/api/v1/orgs/acme-robotics/projects/swarm-acme/tasks/task-acme/keepalive";
const orgPath = "/dashboard/api/v1/orgs/acme-robotics/sandboxes/always-on";
const ok = (data: unknown) => Response.json({ ok: true, data });

async function mount(
  view: ReactNode,
  reply: (path: string, init?: RequestInit) => Response
) {
  const fetch = vi.fn<typeof globalThis.fetch>(async (input, init) =>
    reply(String(input), init)
  );
  const api = createBftApi({ fetch, csrfToken: () => "test-csrf" });
  await act(async () => {
    render(<ApiContext value={api}>{view}</ApiContext>);
  });
  return { fetch, user: userEvent.setup() };
}

const taskView = (
  <TaskKeepaliveSection org={org} project="swarm-acme" task="task-acme" />
);

afterEach(cleanup);

describe("task always-on sandbox", () => {
  it("shows the default duration and cost before granting, then releases with confirmation", async () => {
    let until: string | null = null;
    const { fetch, user } = await mount(taskView, (_path, init) => {
      if (init?.method === "PUT") {
        until = expires;
        return ok({ keepalive_until: until });
      }
      if (init?.method === "DELETE") {
        until = null;
        return ok({ keepalive_until: until });
      }
      return ok({ ...status, keepalive_until: until });
    });

    await user.click(screen.getByRole("button", { name: "Turn on" }));
    const dialog = within(screen.getByRole("dialog", { name: "Turn on always-on" }));
    expect(dialog.getByRole("radio", { name: "7 days" })).toBeChecked();
    expect(dialog.getByText("2 / 4 seats in use")).toBeInTheDocument();
    expect(dialog.getByText(/\$20\.03/)).toBeInTheDocument();
    expect(dialog.getByText(/This Swarm has no persistent volume/)).toBeInTheDocument();

    await user.click(dialog.getByRole("radio", { name: "30 days" }));
    expect(dialog.getByText(/About \$85\.82/)).toBeInTheDocument();
    await user.click(dialog.getByRole("button", { name: "Turn on always-on" }));

    expect(await screen.findByRole("button", { name: "Renew" })).toBeEnabled();
    expect(fetch).toHaveBeenCalledWith(
      taskPath,
      expect.objectContaining({
        method: "PUT",
        body: JSON.stringify({ days: 30 }),
      })
    );

    await user.click(screen.getByRole("button", { name: "Renew" }));
    const renewal = within(screen.getByRole("dialog", { name: "Renew always-on" }));
    expect(renewal.getByRole("radio", { name: "7 days" })).toBeChecked();
    expect(renewal.getByText(/^Current expiry /)).toBeInTheDocument();
    expect(
      renewal.getByText("This duration will shorten the current lease.")
    ).toBeInTheDocument();
    await user.click(renewal.getByRole("button", { name: "Cancel" }));

    await user.click(screen.getByRole("button", { name: "Release" }));
    const release = within(screen.getByRole("dialog", { name: "Release always-on?" }));
    expect(fetch).not.toHaveBeenCalledWith(
      taskPath,
      expect.objectContaining({ method: "DELETE" })
    );
    await user.click(release.getByRole("button", { name: "Release always-on" }));
    expect(await screen.findByRole("button", { name: "Turn on" })).toBeEnabled();
    expect(fetch).toHaveBeenCalledWith(
      taskPath,
      expect.objectContaining({ method: "DELETE" })
    );
  });

  it("shows expiry without write controls to an ordinary member", async () => {
    await mount(taskView, () =>
      ok({ ...status, can_manage: false, keepalive_until: expires })
    );
    expect(screen.getByText(/^On until /)).toBeInTheDocument();
    expect(screen.queryByRole("button")).toBeNull();
  });

  it("disables grants and explains how to obtain seats when the quota is zero", async () => {
    await mount(taskView, () => ok({ ...status, quota: { limit: 0, occupied: 0 } }));
    expect(screen.getByRole("button", { name: "Turn on" })).toBeDisabled();
    expect(screen.getByText(/Contact platform support/)).toBeInTheDocument();
  });

  it("hides tasks without a sandbox and explains when an existing sandbox has stopped", async () => {
    await mount(taskView, () => ok({ ...status, has_sandbox: false, eligible: false }));
    expect(screen.queryByRole("region", { name: "Always-on sandbox" })).toBeNull();
    cleanup();

    await mount(taskView, () => ok({ ...status, eligible: false }));
    expect(screen.getByRole("button", { name: "Turn on" })).toBeDisabled();
    expect(screen.getByText("This task needs a running sandbox.")).toBeInTheDocument();
  });

  it.each([
    { label: "grant at capacity", expiry: null, occupied: 4, disabled: true },
    { label: "renewal at capacity", expiry: expires, occupied: 4, disabled: false },
    { label: "renewal over capacity", expiry: expires, occupied: 5, disabled: true },
  ])("checks seats for $label", async ({ expiry, occupied, disabled }) => {
    const { user } = await mount(taskView, () =>
      ok({ ...status, keepalive_until: expiry, quota: { limit: 4, occupied } })
    );
    await user.click(
      screen.getByRole("button", { name: expiry ? "Renew" : "Turn on" })
    );
    const action = expiry ? "Renew always-on" : "Turn on always-on";
    const dialog = within(screen.getByRole("dialog", { name: action }));
    expect(dialog.getByRole("button", { name: action })).toHaveProperty(
      "disabled",
      disabled
    );
    await user.click(dialog.getByRole("button", { name: "Cancel" }));
  });

  it("refreshes capacity when the dialog opens again after a seat is released", async () => {
    let occupied = 4;
    const { user } = await mount(taskView, () =>
      ok({ ...status, quota: { limit: 4, occupied } })
    );

    await user.click(screen.getByRole("button", { name: "Turn on" }));
    const dialog = within(screen.getByRole("dialog", { name: "Turn on always-on" }));
    expect(dialog.getByRole("button", { name: "Turn on always-on" })).toBeDisabled();
    await user.click(dialog.getByRole("button", { name: "Cancel" }));

    occupied = 3;
    await user.click(screen.getByRole("button", { name: "Turn on" }));
    const reopened = within(screen.getByRole("dialog", { name: "Turn on always-on" }));
    expect(await reopened.findByText("3 / 4 seats in use")).toBeInTheDocument();
    expect(reopened.getByRole("button", { name: "Turn on always-on" })).toBeEnabled();
    await user.click(reopened.getByRole("button", { name: "Cancel" }));
  });

  it("reports a failed status read without announcing an action error", async () => {
    await mount(taskView, () =>
      Response.json(
        {
          ok: false,
          error: { code: "runtime_unavailable", message: "Unavailable" },
        },
        { status: 503 }
      )
    );
    expect(
      screen.getByText("Could not load the always-on status.")
    ).toBeInTheDocument();
    expect(screen.queryByRole("alert")).toBeNull();
  });

  it("names the task in the release confirmation dialog when taskTitle is provided", async () => {
    let until: string | null = expires;
    const { fetch, user } = await mount(
      <TaskKeepaliveSection
        org={org}
        project="swarm-acme"
        task="task-acme"
        taskTitle="Deploy billing hotfix"
      />,
      (_path, init) => {
        if (init?.method === "DELETE") {
          until = null;
          return ok({ keepalive_until: until });
        }
        return ok({ ...status, keepalive_until: until });
      }
    );

    await user.click(screen.getByRole("button", { name: "Release" }));
    const dialog = within(
      screen.getByRole("dialog", {
        name: "Release always-on for “Deploy billing hotfix”?",
      })
    );
    await user.click(dialog.getByRole("button", { name: "Keep always-on" }));
    expect(fetch).not.toHaveBeenCalledWith(
      taskPath,
      expect.objectContaining({ method: "DELETE" })
    );

    await user.click(screen.getByRole("button", { name: "Release" }));
    const confirmed = within(
      screen.getByRole("dialog", {
        name: "Release always-on for “Deploy billing hotfix”?",
      })
    );
    await user.click(confirmed.getByRole("button", { name: "Release always-on" }));
    expect(await screen.findByRole("button", { name: "Turn on" })).toBeEnabled();
    expect(fetch).toHaveBeenCalledWith(
      taskPath,
      expect.objectContaining({ method: "DELETE" })
    );
  });

  it("hides the feature on a Privacy Swarm", async () => {
    const { fetch } = await mount(taskView, () =>
      Response.json(
        {
          ok: false,
          error: {
            code: "keepalive_disallowed_in_privacy_swarm",
            message: "Unavailable",
          },
        },
        { status: 403 }
      )
    );
    expect(fetch).toHaveBeenCalled();
    expect(screen.queryByRole("region", { name: "Always-on sandbox" })).toBeNull();
  });
});

it("renders a redacted Team Workspace and releases only the confirmed workload", async () => {
  const workspace = {
    can_release: true,
    source_kind: "team_workspace",
    label: "Team Workspace",
    workload_id: "workload_acme_workspace",
    state: "starting",
    started_at: null,
    keepalive_until: expires,
    task_count: 2,
  };
  const swarm = {
    ...workspace,
    can_release: false,
    source_kind: "agent_swarm",
    label: "Agent Swarm",
    workload_id: "workload_acme_swarm",
  };
  let rows = [workspace, swarm];
  const releasePath = `${orgPath}/${workspace.workload_id}/release`;
  const { fetch, user } = await mount(
    <AlwaysOnSandboxesPage org={org} />,
    (path, init) => {
      if (path === releasePath && init?.method === "POST") {
        rows = [swarm];
        return ok({ released: 2 });
      }
      return ok({ limit: 4, occupied: rows.length, workloads: rows });
    }
  );

  expect(
    screen.getByRole("heading", { name: "2 / 4 seats in use" })
  ).toBeInTheDocument();
  const row = screen.getByText("Team Workspace").closest("li");
  if (!row) throw new Error("Missing Team Workspace row");
  await user.click(within(row).getByRole("button", { name: "Release" }));

  const dialog = within(
    screen.getByRole("dialog", { name: "Release always-on for “Team Workspace”?" })
  );
  expect(dialog.getByText(/workload_acme_workspace/)).toBeInTheDocument();
  expect(fetch).not.toHaveBeenCalledWith(releasePath, expect.anything());
  await user.click(dialog.getByRole("button", { name: "Release always-on" }));
  expect(
    await screen.findByRole("heading", { name: "1 / 4 seats in use" })
  ).toBeInTheDocument();
  expect(screen.queryByText("Team Workspace")).toBeNull();
  const restrictedRow = screen.getByText("Agent Swarm").closest("li");
  if (!restrictedRow) throw new Error("Missing restricted Swarm row");
  expect(within(restrictedRow).queryByRole("button", { name: "Release" })).toBeNull();
});
