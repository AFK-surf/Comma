import { expect, test, type Route } from "@playwright/test";
import { installBrowserTestSession } from "../../../e2e/helpers/browser-auth";

test("shows a recovery workload's business owner while hiding healthy workloads", async ({
  page,
}) => {
  const base = "http://127.0.0.1:65534";
  await installBrowserTestSession(page, {
    apiBaseUrl: base,
    email: "compute@example.com",
    token: "comma_sess_compute",
    userId: "usr_compute",
  });
  await page.addInitScript(() =>
    localStorage.setItem("comma.activeWorkspaceId", "wsp_compute")
  );
  const healthyShell = {
    id: "healthy_shell",
    name: "Default Shell",
    environment_id: "env_compute",
    kind: "shell",
    observed_state: "ready",
    phase: "ready",
    revision: 1,
    generation: 1,
    location: { provider: "agent_vmm", registration_id: "registration" },
    actions: { rename: true, delete: true },
  };
  const workload = {
    id: "meeting_workload",
    name: "Weekly sync bot",
    environment_id: "env_compute",
    kind: "meeting_runtime",
    observed_state: "failed",
    phase: "action_required",
    problem: { code: "host_unreachable", retryable: false },
    revision: 1,
    generation: 1,
    location: { provider: "agent_vmm", registration_id: "registration" },
    actions: { rename: true, delete: false },
    uses: [{ kind: "meeting", id: "mtg_weekly", label: "Weekly sync" }],
  };
  const handle = async (route: Route) => {
    const request = route.request(),
      path = new URL(request.url()).pathname;
    const respond = (value: unknown, status = 200) =>
      route.fulfill({
        status,
        headers: {
          "access-control-allow-origin":
            request.headers().origin ?? "http://127.0.0.1:4173",
          "access-control-allow-credentials": "true",
          "access-control-allow-headers": "content-type,x-comma-session-transport",
          "access-control-allow-methods": "GET,OPTIONS",
          "content-type": "application/json",
        },
        body: JSON.stringify(value),
      });
    if (request.method() === "OPTIONS") return respond({}, 204);
    if (path === "/v1/comma/workspaces")
      return respond({
        data: [
          { id: "wsp_compute", group_id: "grp_compute", name: "Compute workspace" },
          { id: "wsp_other", group_id: "grp_other", name: "Other workspace" },
        ],
      });
    if (path.endsWith("/compute"))
      return respond({
        environments: [],
        workloads: [healthyShell, workload],
        next_workload_cursor: null,
      });
    if (path.endsWith("/compute/workloads/meeting_workload"))
      return respond({ workload });
    if (path.endsWith("/devices")) return respond({ devices: [], next_cursor: null });
    return respond({ data: [] });
  };
  await page.route(`${base}/v1/comma/workspaces**`, handle);
  await page.goto("/#/settings");
  await page.getByRole("button", { name: "Devices", exact: true }).click();
  await expect(
    page.getByRole("button", { name: "Open Default Shell", exact: true })
  ).toHaveCount(0);
  await page.getByRole("button", { name: "Open Weekly sync bot", exact: true }).click();
  await expect(
    page.getByRole("button", { name: "Delete Shell", exact: true })
  ).toHaveCount(0);
  await expect(page.getByText("Weekly sync", { exact: true })).toBeVisible();
  await expect(
    page.getByText(
      "Managed by its linked meeting or service. Use that feature to stop or remove it.",
      { exact: true }
    )
  ).toBeVisible();
});
