import { cleanup, render, screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { afterEach, describe, expect, it, vi } from "vitest";
import { createBftApi, dataPolicySchema, type BftDataPolicy } from "../src/api";
import { DataPolicyPage } from "../src/DataPolicyPage";
import { ApiContext } from "../src/resource";

afterEach(cleanup);

const basePolicy = (overrides: Partial<BftDataPolicy> = {}): BftDataPolicy =>
  dataPolicySchema.parse({
    memory_writers: { restricted: false, writers: [] },
    supervisors: [],
    inbound_whitelist: {
      restricted: true,
      deny_external: false,
      locked: false,
      members: [{ connect_id: "feishu-cn", id: "ou_manual" }],
      departments: [
        { connect_id: "feishu-cn", department_id: "od_eng", include_children: true },
      ],
    },
    lead_principals: [{ connect_id: "feishu-cn", id: "ou_lead" }],
    department_principals_count: 14,
    connects: [
      { connect_id: "slack-main", provider: "slack", name: "Acme Slack" },
      { connect_id: "feishu-cn", provider: "feishu", name: "Acme Feishu" },
    ],
    ...overrides,
  });

const swarms = [{ id: "prj_eng", name: "Engineering", slug: "engineering" }];

function renderPage(policy: BftDataPolicy) {
  const api = createBftApi();
  vi.spyOn(api, "taskHandoffPolicy").mockResolvedValue({
    allow_cft_to_personal: false,
    allow_personal_to_cft: false,
  });
  vi.spyOn(api, "dataPolicy").mockResolvedValue(policy);
  vi.spyOn(api, "dataPolicyDescribe").mockResolvedValue({
    ou_manual: { id: "ou_manual", name: "Lin Mei", email: "lin@example.com" },
    ou_lead: { id: "ou_lead", name: "Chen Bo", email: "chen@example.com" },
  });
  vi.spyOn(api, "dataPolicyDepartments").mockResolvedValue({
    departments: [
      {
        id: "od_eng",
        name: "Engineering",
        path: "R&D / Engineering",
        parent_id: "od_rd",
      },
      { id: "od_des", name: "Design", path: "Product / Design", parent_id: "od_prod" },
    ],
    complete: true,
  });
  const changeSpy = vi
    .spyOn(api, "changeDataPolicy")
    .mockImplementation(async (_org, _prj, next) => {
      if (next.kind === "inbound_whitelist") {
        return {
          ...policy,
          inbound_whitelist: {
            ...policy.inbound_whitelist,
            restricted: next.restricted,
            deny_external: next.deny_external,
            members: next.members,
            departments: next.departments,
          },
        };
      }
      return policy;
    });

  render(
    <ApiContext.Provider value={api}>
      <DataPolicyPage org="acme" swarms={swarms} />
    </ApiContext.Provider>
  );

  return { api, changeSpy };
}

describe("DataPolicyPage inbound whitelist", () => {
  it("renders saved departments by resolved path, people by name/email, and toggles deny_external", async () => {
    const user = userEvent.setup();
    const { changeSpy } = renderPage(basePolicy());

    expect(await screen.findByText("R&D / Engineering")).toBeTruthy();
    expect(await screen.findByText("Lin Mei")).toBeTruthy();
    expect(screen.getByText(/14 department members synced/)).toBeTruthy();

    const denyToggle = screen.getByRole("switch", { name: /Block external users/ });
    await user.click(denyToggle);

    expect(changeSpy).toHaveBeenCalledWith("acme", "prj_eng", {
      kind: "inbound_whitelist",
      restricted: true,
      deny_external: true,
      members: [{ connect_id: "feishu-cn", id: "ou_manual" }],
      departments: [
        { connect_id: "feishu-cn", department_id: "od_eng", include_children: true },
      ],
    });
  });

  it("adds a department through DepartmentDialog with filter and include_children", async () => {
    const user = userEvent.setup();
    const { changeSpy } = renderPage(basePolicy());

    expect(await screen.findByText("R&D / Engineering")).toBeTruthy();

    await user.click(screen.getByRole("button", { name: "Add department" }));
    const dialog = await screen.findByRole("dialog");

    const filterInput = await within(dialog).findByRole("textbox", {
      name: "Filter departments",
    });
    await user.type(filterInput, "Design");

    const deptTrigger = within(dialog).getByRole("button", { name: /Department/ });
    await user.click(deptTrigger);
    const option = await screen.findByRole("option", { name: "Product / Design" });
    await user.click(option);

    await user.click(
      within(dialog).getByRole("switch", { name: /Include sub-departments/ })
    );
    await user.click(within(dialog).getByRole("button", { name: "Add department" }));

    expect(changeSpy).toHaveBeenCalledWith("acme", "prj_eng", {
      kind: "inbound_whitelist",
      restricted: true,
      deny_external: false,
      members: [{ connect_id: "feishu-cn", id: "ou_manual" }],
      departments: [
        { connect_id: "feishu-cn", department_id: "od_eng", include_children: true },
        { connect_id: "feishu-cn", department_id: "od_des", include_children: false },
      ],
    });
  });

  it("removes an existing department", async () => {
    const user = userEvent.setup();
    const { changeSpy } = renderPage(basePolicy());

    expect(await screen.findByText("R&D / Engineering")).toBeTruthy();

    await user.click(
      screen.getByRole("button", { name: "Remove department R&D / Engineering" })
    );

    expect(changeSpy).toHaveBeenCalledWith("acme", "prj_eng", {
      kind: "inbound_whitelist",
      restricted: true,
      deny_external: false,
      members: [{ connect_id: "feishu-cn", id: "ou_manual" }],
      departments: [],
    });
  });

  it("locks controls and hides add/remove actions for a cxo Swarm", async () => {
    renderPage(
      basePolicy({
        inbound_whitelist: {
          restricted: true,
          deny_external: false,
          locked: true,
          members: [{ connect_id: "feishu-cn", id: "ou_manual" }],
          departments: [],
        },
      })
    );

    expect(await screen.findByText(/always holds the organization/)).toBeTruthy();
    expect(
      (screen.getByRole("switch", { name: /Block external users/ }) as HTMLInputElement)
        .disabled
    ).toBe(true);
    expect(
      (
        screen.getByRole("switch", {
          name: /Only allow listed departments and people/,
        }) as HTMLInputElement
      ).disabled
    ).toBe(true);
    expect(screen.queryByRole("button", { name: "Add department" })).toBeNull();
    expect(screen.queryByRole("button", { name: /Remove ou_manual/ })).toBeNull();
  });
});
