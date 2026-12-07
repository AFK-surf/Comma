import { screen } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { describe, expect, it, vi } from "vitest";
import { makeWorkspaceAlwaysOnModel } from "../src/WorkspaceAlwaysOnModel";
import { WorkspaceAlwaysOnSection } from "../src/WorkspaceAlwaysOnSection";
import { mountModel, ok, refuse, review, settle } from "./support";

const baseAlwaysOn = {
  user_id: "usr_one",
  workspace_id: "wsp_one",
  salix_tenant_id: "tnt_one",
  always_on_limit: 0,
  always_on_revision: 0,
  always_on_max: 1000,
  occupied: 0,
  estimated_monthly_credits_per_seat: 85_824_000,
  workloads: [],
};

describe("Workspace always-on sandboxes", () => {
  it("sets the personal Workspace's always-on seat limit and reloads", async () => {
    const get = vi
      .fn()
      .mockReturnValueOnce(ok(baseAlwaysOn))
      .mockReturnValueOnce(
        ok({ ...baseAlwaysOn, always_on_limit: 2, always_on_revision: 1 })
      );
    const setLimit = vi.fn().mockReturnValue(
      ok({
        command_id: "cmd_1",
        user_id: "usr_one",
        workspace_id: "wsp_one",
        always_on_limit: 2,
        always_on_revision: 1,
        previous_limit: 0,
      })
    );
    const view = mountModel(makeWorkspaceAlwaysOnModel("usr_one"), {
      api: {
        getUserWorkspaceAlwaysOn: get,
        setUserWorkspaceAlwaysOnLimit: setLimit,
      },
    });
    const user = userEvent.setup({ delay: null });

    view.render(<WorkspaceAlwaysOnSection model={view.model} />);
    await settle();

    expect(screen.getByText("0 of 0")).toBeVisible();
    await user.click(screen.getByRole("button", { name: "Change always-on seats" }));
    const input = screen.getByRole("textbox", { name: "Always-on seats" });
    await user.clear(input);
    await user.type(input, "2");
    await user.click(screen.getByRole("button", { name: "Review…" }));
    await settle();

    await review(user, "Set always-on seats?", "Allow personal pilot");
    await settle();

    expect(setLimit).toHaveBeenCalledWith(
      "usr_one",
      expect.objectContaining({
        limit: 2,
        expectedRevision: 0,
        confirmation: "WORKSPACE-ALWAYS-ON usr_one 2",
        reason: "Allow personal pilot",
      })
    );
    expect(screen.getByText("0 of 2")).toBeVisible();
  });

  it("releases an active always-on workload", async () => {
    const activeView = {
      ...baseAlwaysOn,
      always_on_limit: 1,
      always_on_revision: 1,
      occupied: 1,
      workloads: [
        {
          workload_id: "wkl_personal_1",
          kind: "member_coding_sandbox",
          group_id: "grp_one",
          state: "ready",
          keepalive_until: "2027-01-22T10:00:00Z",
          started_at: "2027-01-15T10:00:00Z",
          task_count: 1,
        },
      ],
    };
    const release = vi.fn().mockReturnValue(
      ok({
        command_id: "cmd_rel_1",
        user_id: "usr_one",
        workspace_id: "wsp_one",
        workload_id: "wkl_personal_1",
        released: 1,
      })
    );
    const view = mountModel(makeWorkspaceAlwaysOnModel("usr_one"), {
      api: {
        getUserWorkspaceAlwaysOn: vi
          .fn()
          .mockReturnValueOnce(ok(activeView))
          .mockReturnValueOnce(ok({ ...activeView, occupied: 0, workloads: [] })),
        releaseUserWorkspaceAlwaysOn: release,
      },
    });
    const user = userEvent.setup({ delay: null });

    view.render(<WorkspaceAlwaysOnSection model={view.model} />);
    await settle();

    await user.click(
      screen.getByRole("button", {
        name: "Release always-on sandbox wkl_personal_1",
      })
    );
    await settle();
    await review(user, "Release always-on sandbox?", "Emergency stop");
    await settle();

    expect(release).toHaveBeenCalledWith(
      "usr_one",
      "wkl_personal_1",
      expect.objectContaining({
        confirmation: "RELEASE wkl_personal_1",
        reason: "Emergency stop",
      })
    );
  });

  it("hides silently when the server returns 404 (e.g. guest workspace)", async () => {
    const view = mountModel(makeWorkspaceAlwaysOnModel("usr_guest"), {
      api: {
        getUserWorkspaceAlwaysOn: vi.fn().mockReturnValue(refuse(404, "not_found")),
      },
    });

    view.render(<WorkspaceAlwaysOnSection model={view.model} />);
    await settle();

    expect(screen.queryByText("Always-on seats")).toBeNull();
  });
});
