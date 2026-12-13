import { cleanup, render, screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { afterEach, describe, expect, it, vi } from "vitest";
import { BftApiError, createBftApi } from "../src/api";
import { HireOperatorDialog } from "../src/HireOperatorDialog";
import { messages } from "../src/messages";
import { hireRequest, initialHireForm, templateCharter } from "../src/operatorModel";
import { ApiContext } from "../src/resource";

afterEach(cleanup);

const t = messages.operators;

const options = {
  can_create: true,
  can_assign_department: false,
  members: [
    { id: "usr_maya", name: "Maya Chen", email: "maya@example.com" },
    { id: "usr_lin", name: "Lin Wu", email: "lin@example.com" },
  ],
  members_complete: true,
  departments: [],
  plugins: [{ plugin_id: "plg1_1", name: "Linear", description: null }],
  plugins_status: "ok" as const,
  handover_sources: [],
  defaults: { probation_days: 7, timezone: "UTC", work_beat_cron: "0 9 * * 1-5" },
};

function setup(canCreate = true, membersComplete = true) {
  const api = createBftApi();
  vi.spyOn(api, "operatorHireOptions").mockResolvedValue({
    ...options,
    can_create: canCreate,
    members_complete: membersComplete,
  });
  const hire = vi.spyOn(api, "hireOperator").mockResolvedValue({
    project: { id: "prj_1", name: "x" },
    href: "/orgs/acme/projects/prj_1",
  });
  render(
    <ApiContext value={api}>
      <HireOperatorDialog onClose={() => undefined} org="acme" viewerId="usr_maya" />
    </ApiContext>
  );
  return { hire, user: userEvent.setup() };
}

describe("HireOperatorDialog", () => {
  it("hires with the template defaults, the viewer as lead and a one-week probation", async () => {
    const { hire, user } = setup();

    await screen.findByDisplayValue(t.templates.customer_support.name);
    expect(
      screen.getByRole("radio", { name: t.probationPresets["7"] ?? "" })
    ).toBeChecked();
    expect(screen.getByText("Maya Chen · maya@example.com")).toBeInTheDocument();

    await user.click(screen.getByRole("button", { name: t.hireConfirm }));

    await waitFor(() => expect(hire).toHaveBeenCalledTimes(1));
    expect(hire.mock.calls[0]?.[0]).toBe("acme");
    expect(hire.mock.calls[0]?.[1]).toMatchObject({
      name: t.templates.customer_support.name,
      role_template: "customer_support",
      charter: templateCharter("customer_support"),
      lead_user_id: "usr_maya",
      probation_days: 7,
      plugin_ids: [],
      work_beat_cron: "0 9 * * 1-5",
    });
    // No mentor unless one is picked.
    expect(hire.mock.calls[0]?.[1]).not.toHaveProperty("mentor_user_id");
  });

  it("hires with an optional mentor, never offering the lead, and says when it is refused", async () => {
    const { hire, user } = setup();
    await screen.findByDisplayValue(t.templates.customer_support.name);
    hire.mockRejectedValueOnce(
      new BftApiError(422, "Check the highlighted field.", "invalid_operator", {
        mentor_user_id: "is invalid",
      })
    );

    await user.click(screen.getByRole("button", { name: t.mentorOptionalLabel }));
    // Maya is the lead.
    expect(
      screen.queryByRole("button", { name: /maya@example.com/ })
    ).not.toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: /lin@example.com/ }));
    expect(screen.getByText("Lin Wu · lin@example.com")).toBeInTheDocument();

    await user.click(screen.getByRole("button", { name: t.hireConfirm }));
    expect(await screen.findByText(t.errors.mentor)).toBeInTheDocument();
    expect(hire.mock.calls[0]?.[1]).toMatchObject({
      lead_user_id: "usr_maya",
      mentor_user_id: "usr_lin",
    });

    // Making the mentor the lead leaves no mentor.
    await user.click(screen.getByRole("button", { name: t.leadLabel }));
    await user.click(screen.getByRole("button", { name: /lin@example.com/ }));
    await user.click(screen.getByRole("button", { name: t.hireConfirm }));
    await waitFor(() => expect(hire).toHaveBeenCalledTimes(2));
    expect(hire.mock.calls[1]?.[1]).toMatchObject({ lead_user_id: "usr_lin" });
    expect(hire.mock.calls[1]?.[1]).not.toHaveProperty("mentor_user_id");
  });

  it("takes another probation and a tool, and refuses a length over 90 days", async () => {
    const { hire, user } = setup();
    await screen.findByDisplayValue(t.templates.customer_support.name);

    await user.click(
      screen.getByRole("radio", { name: new RegExp(t.templates.compute_ops.title) })
    );
    expect(screen.getByDisplayValue(t.templates.compute_ops.name)).toBeInTheDocument();
    await user.click(screen.getByRole("checkbox", { name: "Linear" }));

    await user.click(screen.getByRole("radio", { name: t.probationCustom }));
    const days = screen.getByRole("textbox", { name: t.daysLabel });
    await user.clear(days);
    await user.type(days, "91");
    await user.click(screen.getByRole("button", { name: t.hireConfirm }));
    expect(await screen.findByText(t.errors.probation)).toBeInTheDocument();
    expect(hire).not.toHaveBeenCalled();

    await user.click(
      screen.getByRole("radio", { name: t.probationPresets["0"] ?? "" })
    );
    await user.click(screen.getByRole("button", { name: t.hireConfirm }));

    await waitFor(() => expect(hire).toHaveBeenCalledTimes(1));
    expect(hire.mock.calls[0]?.[1]).toMatchObject({
      role_template: "compute_ops",
      probation_days: 0,
      plugin_ids: ["plg1_1"],
    });
  });

  it("fills the charter with each role's way of working, and names its persona", async () => {
    const { user } = setup();
    await screen.findByDisplayValue(t.templates.customer_support.name);
    const charter = () =>
      (
        screen.getByRole("textbox", {
          name: new RegExp(t.charterLabel),
        }) as HTMLTextAreaElement
      ).value;

    expect(charter()).toContain(t.styleTitle);
    expect(charter()).toContain(t.templates.customer_support.style);
    expect(charter()).not.toContain(t.templates.customer_support.persona);
    expect(
      screen.getByText(new RegExp(t.templates.customer_support.persona))
    ).toBeInTheDocument();

    await user.click(
      screen.getByRole("radio", {
        name: new RegExp(t.templates.engineering_oncall.title),
      })
    );
    expect(charter()).toContain(t.templates.engineering_oncall.style);
    expect(charter()).not.toContain(t.templates.customer_support.style);

    await user.click(
      screen.getByRole("radio", { name: new RegExp(t.templates.custom.title) })
    );
    expect(charter()).toBe(`${t.styleTitle}\n${t.templates.custom.style}`);
  });

  it("says so and does not submit when the member may not create a Swarm", async () => {
    setup(false);
    expect(await screen.findByText(t.cannotHire)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: t.hireConfirm })).toBeDisabled();
  });

  it("names the colleague it takes over from only when one is picked", () => {
    const form = initialHireForm("usr_maya", "customer_support", "UTC");
    expect(hireRequest(form)).not.toHaveProperty("handover_from_project_id");
    expect(hireRequest({ ...form, handoverFrom: "prj_old" })).toMatchObject({
      handover_from_project_id: "prj_old",
    });
  });

  it("says when only part of the members are listed as leads", async () => {
    setup(true, false);
    expect(await screen.findByText(t.leadListPartial)).toBeInTheDocument();
  });
});
