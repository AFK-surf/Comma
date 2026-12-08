import { cleanup, render, screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { afterEach, describe, expect, it, vi } from "vitest";
import {
  BftNotFoundError,
  createBftApi,
  dataPolicySchema,
  type BftDataPolicy,
  type BftDataPolicyBlock,
  type BftDataPolicyPendingRequest,
} from "../src/api";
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

function renderPage(
  policy: BftDataPolicy,
  blocks: BftDataPolicyBlock[] | Error = [],
  pending: BftDataPolicyPendingRequest[] = []
) {
  const api = createBftApi();
  vi.spyOn(api, "dataPolicyPendingRequests").mockResolvedValue(pending);
  if (blocks instanceof Error)
    vi.spyOn(api, "dataPolicyRecentBlocks").mockRejectedValue(blocks);
  else vi.spyOn(api, "dataPolicyRecentBlocks").mockResolvedValue(blocks);
  vi.spyOn(api, "taskHandoffPolicy").mockResolvedValue({
    allow_cft_to_personal: false,
    allow_personal_to_cft: false,
  });
  vi.spyOn(api, "dataPolicy").mockResolvedValue(policy);
  vi.spyOn(api, "dataPolicyDescribe").mockResolvedValue({
    ou_manual: { id: "ou_manual", name: "Lin Mei", email: "lin@example.com" },
    ou_lead: { id: "ou_lead", name: "Chen Bo", email: "chen@example.com" },
    ou_wang: { id: "ou_wang", name: "Wang Fang", email: "wang@example.com" },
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

  it("asks before turning a gate off, saying who gets in", async () => {
    const user = userEvent.setup();
    const { changeSpy } = renderPage(
      basePolicy({
        inbound_whitelist: {
          restricted: true,
          deny_external: true,
          locked: false,
          members: [],
          departments: [],
        },
      })
    );

    await user.click(
      await screen.findByRole("switch", { name: /Block external users/ })
    );
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).getByText("High risk")).toBeTruthy();
    expect(
      within(dialog).getByText(/People from other companies can then/)
    ).toBeTruthy();
    expect(changeSpy).not.toHaveBeenCalled();

    await user.click(within(dialog).getByRole("button", { name: "Turn off" }));
    expect(changeSpy).toHaveBeenCalledWith("acme", "prj_eng", {
      kind: "inbound_whitelist",
      restricted: true,
      deny_external: false,
      members: [],
      departments: [],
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

  it("words each department's last sync and what to do when it failed", async () => {
    renderPage(
      basePolicy({
        inbound_sync: {
          synced_at: 0,
          unresolved: 2,
          truncated: false,
          departments: [
            {
              connect_id: "feishu-cn",
              department_id: "od_eng",
              count: 0,
              status: "failed",
              reason: "directory_incomplete",
            },
          ],
        },
      })
    );

    expect(await screen.findByText("R&D / Engineering")).toBeTruthy();
    expect(screen.getByText(/Could not read the contacts/)).toBeTruthy();
    expect(screen.getByText(/2 leads are not in Feishu\/Lark contacts/)).toBeTruthy();
    expect(document.body.textContent).not.toMatch(/directory_incomplete/);
  });
});

const block = (overrides: Partial<BftDataPolicyBlock>): BftDataPolicyBlock => ({
  at: 1_795_000_000_000,
  first_at: 1_795_000_000_000,
  count: 1,
  provider: "feishu",
  connect_id: "feishu-cn",
  id: "ou_wang",
  external: false,
  chat_type: "p2p",
  reason: "not_in_inbound_whitelist",
  decision: "deny",
  ...overrides,
});

describe("DataPolicyPage recently blocked", () => {
  it("shows who and when first, newest first; five until asked for all", async () => {
    const user = userEvent.setup();
    renderPage(basePolicy(), [
      block({ count: 3, at: 1_795_000_900_000 }),
      block({ id: "ou_outsider", external: true, reason: "external_sender" }),
      block({ id: "ou_manual", chat_type: "group", reason: "chat_not_authorized" }),
      ...[1, 2, 3].map((n) => block({ id: `ou_more_${n}`, at: 1_794_000_000_000 + n })),
    ]);

    const list = await screen.findByRole("list", { name: "Recently blocked" });
    expect(await within(list).findByText("Wang Fang")).toBeTruthy();
    const rows = within(list).getAllByRole("listitem");
    expect(rows).toHaveLength(5);
    expect(rows[0]?.textContent).toMatch(/Wang Fang/);
    expect(rows[0]?.textContent).toMatch(/Not on the list · Private chat · 3 times/);
    expect(within(list).getByText(/From another company/)).toBeTruthy();
    expect(within(list).getByText(/Ask the lead to re-add the bot/)).toBeTruthy();
    // No grade on a block: grades are for pending requests.
    expect(list.textContent).not.toMatch(/High risk|Routine/);
    expect(within(list).queryByText(/ou_wang/)).toBeNull();
    expect(list.textContent).not.toMatch(/open_id|tenant|deny_external/);
    // Nothing on the list lets anyone in.
    expect(within(list).queryByRole("button")).toBeNull();

    await user.click(screen.getByRole("button", { name: "Show all (6)" }));
    expect(within(list).getAllByRole("listitem")).toHaveLength(6);
  });

  it("is not shown to a reader the server refuses", async () => {
    renderPage(basePolicy(), new BftNotFoundError("project_not_found"));
    expect(await screen.findByText("R&D / Engineering")).toBeTruthy();
    expect(screen.queryByText("Recently blocked")).toBeNull();
  });
});

const request = (
  id: string,
  level: "high" | "attention" | "normal",
  reason: string,
  created_at: number
): BftDataPolicyPendingRequest => ({
  connect_id: "feishu-cn",
  id,
  via: "p2p",
  level,
  reason,
  department: "Engineering",
  created_at,
});

describe("DataPolicyPage pending requests", () => {
  it("lists each request with its grade, who, why and when, highest grade first", async () => {
    renderPage(
      basePolicy(),
      [],
      [
        request("ou_manual", "normal", "in_department", 1_795_000_900_000),
        request("ou_wang", "attention", "other_department", 1_795_000_000_000),
        request("ou_lead", "high", "no_department", 1_794_000_000_000),
      ]
    );

    expect(await screen.findByText("Chen Bo")).toBeTruthy();
    const cards = screen.getAllByRole("region", {
      name: /^(High risk|Needs a look|Routine):/,
    });
    // One card per request, highest grade first: the grade, then why, who and the department.
    expect(cards.map((card) => card.getAttribute("aria-label"))).toEqual([
      "High risk: Chen Bo",
      "Needs a look: Wang Fang",
      "Routine: Lin Mei",
    ]);
    expect(cards[0]?.textContent).toMatch(/Whitelist request.*High risk/);
    expect(cards[0]?.textContent).toMatch(
      /no department.*Chen Bo.*Engineering.*Private message/
    );
    expect(cards[1]?.textContent).toMatch(/Outside this Swarm's selected departments/);
    expect(cards[2]?.textContent).toMatch(/not synced yet/);
    // Leads decide on the Feishu/Lark card: nothing here approves.
    for (const card of cards) expect(within(card).queryByRole("button")).toBeNull();
  });
});
