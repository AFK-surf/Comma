import { cleanup, render, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { afterEach, describe, expect, it, vi } from "vitest";
import { BftApiError, createBftApi } from "../src/api";
import { HireOperatorDialog } from "../src/HireOperatorDialog";
import { messages } from "../src/messages";
import {
  hireRequest,
  initialHireForm,
  templateCharter,
  type HireDraft,
} from "../src/operatorModel";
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
  plugins: [
    { plugin_id: "plg1_1", name: "Linear", description: null },
    { plugin_id: "hubspot", name: "HubSpot", description: "CRM records" },
    { plugin_id: "blender", name: "Blender", description: null },
  ],
  plugins_status: "ok" as const,
  recommended_plugins: { customer_support: ["hubspot"], compute_ops: ["plg1_1"] },
  handover_sources: [],
  defaults: { timezone: "UTC", work_beat_cron: "0 9 * * 1-5" },
};

const draft: HireDraft = {
  template: "engineering_oncall",
  name: "Night watch",
  charter: "Watch the payment alerts at night.\nRed lines: never restart production.",
};

const charter = () =>
  (
    screen.getByRole("textbox", {
      name: new RegExp(t.charterLabel),
    }) as HTMLTextAreaElement
  ).value;

function setup(canCreate = true, membersComplete = true, drafted?: HireDraft) {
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
      <HireOperatorDialog
        onClose={() => undefined}
        org="acme"
        viewerId="usr_maya"
        {...(drafted ? { draft: drafted } : {})}
      />
    </ApiContext>
  );
  return { hire, user: userEvent.setup() };
}

describe("HireOperatorDialog", () => {
  it("hires with the template defaults and the viewer as lead, who rules on risky actions", async () => {
    const { hire, user } = setup();

    await screen.findByDisplayValue(t.templates.customer_support.name);
    expect(screen.getByText("Maya Chen · maya@example.com")).toBeInTheDocument();
    expect(screen.getByText(t.leadHint)).toBeInTheDocument();

    await user.click(screen.getByRole("button", { name: t.hireConfirm }));

    await waitFor(() => expect(hire).toHaveBeenCalledTimes(1));
    expect(hire.mock.calls[0]?.[0]).toBe("acme");
    // The whole request: no mentor unless one is picked.
    expect(hire.mock.calls[0]?.[1]).toEqual({
      name: t.templates.customer_support.name,
      role_template: "customer_support",
      charter: templateCharter("customer_support"),
      lead_user_id: "usr_maya",
      plugin_ids: [],
      timezone: expect.any(String),
      work_beat_cron: "0 9 * * 1-5",
    });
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

  it("takes another role and a tool", async () => {
    const { hire, user } = setup();
    await screen.findByDisplayValue(t.templates.customer_support.name);

    await user.click(
      screen.getByRole("radio", { name: new RegExp(t.templates.compute_ops.title) })
    );
    expect(screen.getByDisplayValue(t.templates.compute_ops.name)).toBeInTheDocument();
    await user.click(screen.getByRole("checkbox", { name: "Linear" }));
    await user.click(screen.getByRole("button", { name: t.hireConfirm }));

    await waitFor(() => expect(hire).toHaveBeenCalledTimes(1));
    expect(hire.mock.calls[0]?.[1]).toMatchObject({
      role_template: "compute_ops",
      name: t.templates.compute_ops.name,
      plugin_ids: ["plg1_1"],
    });
  });

  it("offers the role's data sources first, folds the other tools away and keeps picks across roles", async () => {
    const { hire, user } = setup();
    await screen.findByDisplayValue(t.templates.customer_support.name);

    const sources = screen.getByRole("group", { name: t.pluginsRecommendedLabel });
    expect(
      within(sources)
        .getAllByRole("checkbox")
        .map((box) => box.getAttribute("name"))
    ).toHaveLength(1);
    await user.click(within(sources).getByRole("checkbox", { name: /HubSpot/ }));

    await user.click(screen.getByText(t.pluginsOthers(2)));
    await user.click(screen.getByRole("checkbox", { name: "Blender" }));

    // Another role recommends other sources; what was picked stays picked.
    await user.click(
      screen.getByRole("radio", { name: new RegExp(t.templates.compute_ops.title) })
    );
    expect(
      within(screen.getByRole("group", { name: t.pluginsRecommendedLabel })).getByRole(
        "checkbox",
        { name: "Linear" }
      )
    ).not.toBeChecked();
    expect(screen.getByRole("checkbox", { name: /HubSpot/ })).toBeChecked();

    await user.click(screen.getByRole("button", { name: t.hireConfirm }));
    await waitFor(() => expect(hire).toHaveBeenCalledTimes(1));
    expect(hire.mock.calls[0]?.[1]).toMatchObject({
      role_template: "compute_ops",
      plugin_ids: ["hubspot", "blender"],
    });
  });

  it("fills the charter with each role's responsibilities and red lines only", async () => {
    const { user } = setup();
    await screen.findByDisplayValue(t.templates.customer_support.name);

    expect(charter()).toBe(t.templates.customer_support.charter);

    await user.click(
      screen.getByRole("radio", {
        name: new RegExp(t.templates.engineering_oncall.title),
      })
    );
    expect(charter()).toBe(t.templates.engineering_oncall.charter);

    await user.click(
      screen.getByRole("radio", { name: new RegExp(t.templates.custom.title) })
    );
    expect(charter()).toBe("");
  });

  it("opens an agent's draft for the viewer to check, and hires only when they confirm", async () => {
    const { hire, user } = setup(true, true, draft);

    expect(await screen.findByDisplayValue(draft.name)).toBeInTheDocument();
    expect(charter()).toBe(draft.charter);
    expect(screen.getByText(t.draftNotice)).toBeInTheDocument();
    expect(
      screen.getByRole("radio", {
        name: new RegExp(t.templates.engineering_oncall.title),
      })
    ).toBeChecked();
    // The viewer leads it; no tool is picked for them.
    expect(screen.getByText("Maya Chen · maya@example.com")).toBeInTheDocument();
    for (const box of screen.getAllByRole("checkbox", { hidden: true }))
      expect(box).not.toBeChecked();
    expect(hire).not.toHaveBeenCalled();

    await user.click(screen.getByRole("button", { name: t.hireConfirm }));
    await waitFor(() => expect(hire).toHaveBeenCalledTimes(1));
    expect(hire.mock.calls[0]?.[1]).toEqual({
      name: draft.name,
      role_template: "engineering_oncall",
      charter: draft.charter,
      lead_user_id: "usr_maya",
      plugin_ids: [],
      timezone: expect.any(String),
      work_beat_cron: "0 9 * * 1-5",
    });
  });

  it("no longer calls it an agent's draft once another role is picked", async () => {
    const { user } = setup(true, true, draft);
    await screen.findByDisplayValue(draft.name);

    await user.click(
      screen.getByRole("radio", { name: new RegExp(t.templates.data_ops.title) })
    );
    expect(screen.queryByText(t.draftNotice)).toBeNull();
    expect(screen.getByDisplayValue(t.templates.data_ops.name)).toBeInTheDocument();
    expect(charter()).toBe(t.templates.data_ops.charter);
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
