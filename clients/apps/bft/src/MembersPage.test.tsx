import { cleanup, render, screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { afterEach, describe, expect, it, vi } from "vitest";
import { membersSchema, type BftMembers } from "./api";
import { MembersPage, type MemberWrites } from "./MembersPage";

afterEach(cleanup);

const t3AdminFixtureRaw = {
  viewer: {
    user_id: "usr_owner",
    role: "owner",
    can_manage: true,
    can_grant_owner: true,
  },
  members: [
    {
      user_id: "usr_owner",
      name: "Maya Chen",
      email: "maya@acme.test",
      mobile: null,
      role: "owner",
      joined_at: "2026-01-10T00:00:00Z",
      sso: true,
      sso_provider: "google",
      team_workspace: {
        binding_id: "bnd_1",
        binding_version: 2,
        status: "active",
        team_workspace_id: "ws_team_1",
        comma_email: "maya@acme.test",
        comma_user_id: "cu_1",
        cap_credits: 120_000_000,
        cap_is_custom: true,
        used_credits: 62_500_000,
        remaining_credits: 57_500_000,
        effective_remaining_credits: 57_500_000,
      },
    },
    {
      user_id: "usr_pending",
      name: "Priya Raman",
      email: "priya@acme.test",
      mobile: null,
      role: "member",
      joined_at: "2026-06-01T00:00:00Z",
      sso: false,
      sso_provider: null,
      team_workspace: {
        binding_id: "bnd_2",
        binding_version: 1,
        status: "pending_acceptance",
        team_workspace_id: null,
        comma_email: "priya@acme.test",
        comma_user_id: null,
        invited_at: "2026-11-20T08:00:00Z",
        invited_by_name: "Maya Chen",
        invited_by_email: "maya@acme.test",
        cap_credits: null,
        cap_is_custom: false,
        used_credits: null,
        remaining_credits: null,
        effective_remaining_credits: null,
      },
    },
    {
      user_id: "usr_unbound",
      name: "Wen Li",
      email: "wen@acme.test",
      mobile: null,
      role: "member",
      joined_at: "2026-07-01T00:00:00Z",
      sso: false,
      sso_provider: null,
      team_workspace: null,
    },
  ],
  team_workspace_pool: {
    exists: true,
    pool_billing_account_id: "ba_pool_acme",
    purchased_seats: 6,
    member_count: 8,
    over_purchased_seats: true,
    cft_billed_separately: true,
    default_member_cap_credits: 80_000_000,
    credits_per_seat: 80_000_000,
    window_id: "win_2026_11",
    period_start: "2026-11-01T00:00:00Z",
    period_end: "2026-12-01T00:00:00Z",
    granted_credits: 480_000_000,
    used_credits: 62_500_000,
    remaining_credits: 417_500_000,
  },
};

const t3NonAdminFixtureRaw = {
  viewer: {
    user_id: "usr_pending",
    role: "member",
    can_manage: false,
    can_grant_owner: false,
  },
  members: [
    {
      user_id: "usr_owner",
      name: "Maya Chen",
      email: "maya@acme.test",
      mobile: null,
      role: "owner",
      joined_at: "2026-01-10T00:00:00Z",
      sso: false,
      sso_provider: null,
      team_workspace: null,
    },
  ],
  team_workspace_pool: {
    exists: true,
    pool_billing_account_id: "ba_pool_acme",
    purchased_seats: 6,
    member_count: 8,
    over_purchased_seats: true,
    cft_billed_separately: true,
    default_member_cap_credits: 80_000_000,
    credits_per_seat: 80_000_000,
    window_id: "win_2026_11",
    period_start: "2026-11-01T00:00:00Z",
    period_end: "2026-12-01T00:00:00Z",
  },
};

function makeWrites(overrides: Partial<MemberWrites> = {}): MemberWrites {
  const parsed = membersSchema.parse(t3AdminFixtureRaw);
  return {
    invite: vi.fn().mockResolvedValue(parsed),
    changeRole: vi.fn().mockResolvedValue(parsed),
    remove: vi.fn().mockResolvedValue(parsed),
    bindComma: vi.fn().mockResolvedValue(parsed),
    unbindComma: vi.fn().mockResolvedValue(parsed),
    adjustCreditCap: vi.fn().mockResolvedValue(parsed),
    ...overrides,
  };
}

describe("MembersPage team workspace contract A", () => {
  it("parses T3 Contract A admin payload including null pending_acceptance fields and renders 6 columns", () => {
    const data: BftMembers = membersSchema.parse(t3AdminFixtureRaw);
    render(
      <MembersPage
        members={{ state: "ready", data }}
        onRetry={vi.fn()}
        org="acme"
        orgName="Acme Robotics"
        writes={makeWrites()}
      />
    );

    const strip = screen.getByTestId("bft-team-pool-strip");
    expect(within(strip).getByText(/480,000 credits/)).toBeInTheDocument();
    expect(within(strip).getByText(/62,500 credits/)).toBeInTheDocument();
    expect(
      within(strip).getByText(/CFT group chat usage is billed separately/)
    ).toBeInTheDocument();

    // Active row has Adjust + Rebind + Unbind; pending_acceptance has Rebind + Unbind but NO Adjust; unbound has Bind only.
    expect(screen.getAllByRole("button", { name: "Adjust" })).toHaveLength(1);
    expect(screen.getAllByRole("button", { name: "Unbind" })).toHaveLength(2);
    expect(screen.getAllByRole("button", { name: "Bind" })).toHaveLength(1);
  });

  it("shows shared pool note when cft_billed_separately is false", () => {
    const data: BftMembers = membersSchema.parse({
      ...t3AdminFixtureRaw,
      team_workspace_pool: {
        ...t3AdminFixtureRaw.team_workspace_pool,
        cft_billed_separately: false,
      },
    });
    render(
      <MembersPage
        members={{ state: "ready", data }}
        onRetry={vi.fn()}
        org="acme"
        orgName="Acme Robotics"
        writes={makeWrites()}
      />
    );

    const strip = screen.getByTestId("bft-team-pool-strip");
    expect(
      within(strip).getByText("Shared across Comma for Teams and team workspaces.")
    ).toBeInTheDocument();
    expect(
      within(strip).queryByText(/CFT group chat usage is billed separately/)
    ).not.toBeInTheDocument();
  });

  it("offers only resend and withdraw for a pending invitation", async () => {
    const user = userEvent.setup();
    const parsed = membersSchema.parse(t3AdminFixtureRaw);
    const resendCommaInvite = vi.fn().mockResolvedValue(parsed);
    const revokeCommaInvite = vi.fn().mockResolvedValue(parsed);
    render(
      <MembersPage
        members={{ state: "ready", data: parsed }}
        onRetry={vi.fn()}
        org="acme"
        orgName="Acme Robotics"
        writes={makeWrites({ resendCommaInvite, revokeCommaInvite })}
      />
    );

    expect(screen.getByText("Invited by Maya Chen")).toBeInTheDocument();
    // Only the active row keeps Rebind and Unbind; the pending row only resends or withdraws.
    expect(screen.getAllByRole("button", { name: "Unbind" })).toHaveLength(1);
    expect(screen.getAllByRole("button", { name: "Rebind" })).toHaveLength(1);

    await user.click(screen.getByRole("button", { name: "Resend" }));
    const resend = screen.getByRole("dialog", {
      name: "Resend invitation to Priya Raman?",
    });
    await user.click(within(resend).getByRole("button", { name: "Resend invitation" }));
    expect(resendCommaInvite).toHaveBeenCalledWith("usr_pending");

    await user.click(screen.getByRole("button", { name: "Withdraw" }));
    const revoke = screen.getByRole("dialog", {
      name: "Withdraw invitation for Priya Raman?",
    });
    expect(
      within(revoke).getByRole("button", { name: "Keep invitation" })
    ).toBeInTheDocument();
    await user.click(
      within(revoke).getByRole("button", { name: "Withdraw invitation" })
    );
    expect(revokeCommaInvite).toHaveBeenCalledWith("usr_pending");
  });

  it("hides pool dollar figures for non-admin viewers without rendering $0", () => {
    const data: BftMembers = membersSchema.parse(t3NonAdminFixtureRaw);
    render(
      <MembersPage
        members={{ state: "ready", data }}
        onRetry={vi.fn()}
        org="acme"
        orgName="Acme Robotics"
        writes={makeWrites()}
      />
    );

    const strip = screen.getByTestId("bft-team-pool-strip");
    expect(
      within(strip).getByText(/6 purchased seats \(80,000 credits \/ seat\)/)
    ).toBeInTheDocument();
    expect(within(strip).queryByText(/^0 credits/)).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Adjust" })).not.toBeInTheDocument();
    // Non-admin viewing another member with `team_workspace: null` shows `—`, never `Not bound`.
    expect(screen.queryByText("Not bound")).not.toBeInTheDocument();
  });

  it("rejects empty cap input instead of saving $0 and converts displayed credits to micro-credits", async () => {
    const user = userEvent.setup();
    const adjustCreditCap = vi
      .fn()
      .mockResolvedValue(membersSchema.parse(t3AdminFixtureRaw));
    const data: BftMembers = membersSchema.parse(t3AdminFixtureRaw);
    render(
      <MembersPage
        members={{ state: "ready", data }}
        onRetry={vi.fn()}
        org="acme"
        orgName="Acme Robotics"
        writes={makeWrites({ adjustCreditCap })}
      />
    );

    await user.click(screen.getByRole("button", { name: "Adjust" }));
    const dialog = screen.getByRole("dialog", { name: "Adjust personal credit cap" });
    const input = within(dialog).getByRole("spinbutton");
    await user.clear(input);
    await user.click(within(dialog).getByRole("button", { name: "Save cap" }));
    expect(adjustCreditCap).not.toHaveBeenCalled();

    await user.type(input, "125500");
    await user.click(within(dialog).getByRole("button", { name: "Save cap" }));
    expect(adjustCreditCap).toHaveBeenCalledWith("usr_owner", {
      cap_credits: 125_500_000,
    });
  });
});

// An org from before Team Workspaces: no pool, no seats, nobody bound.
const legacyOrgFixtureRaw = {
  viewer: t3AdminFixtureRaw.viewer,
  members: t3AdminFixtureRaw.members.map((member) => ({
    ...member,
    team_workspace: null,
  })),
  team_workspace_pool: {
    exists: false,
    team_workspaces_enabled: true,
    pool_billing_account_id: null,
    purchased_seats: 0,
    member_count: 3,
    over_purchased_seats: false,
    cft_billed_separately: true,
    default_member_cap_credits: 80_000_000,
    credits_per_seat: 80_000_000,
    window_id: null,
    period_start: null,
    period_end: null,
    granted_credits: 0,
    used_credits: 0,
    remaining_credits: 0,
  },
};

function renderMembers(raw: unknown, writes: MemberWrites = makeWrites()) {
  render(
    <MembersPage
      members={{ state: "ready", data: membersSchema.parse(raw) }}
      onRetry={vi.fn()}
      org="acme"
      orgName="Acme Robotics"
      writes={writes}
    />
  );
}

describe("MembersPage first binding in an org without a pool", () => {
  it("lets an admin bind the first member when the org has Team Workspaces", async () => {
    const user = userEvent.setup();
    const bindComma = vi
      .fn()
      .mockResolvedValue(membersSchema.parse(legacyOrgFixtureRaw));
    renderMembers(legacyOrgFixtureRaw, makeWrites({ bindComma }));

    expect(
      screen.getByRole("columnheader", { name: "Team workspace" })
    ).toBeInTheDocument();
    expect(screen.queryByTestId("bft-team-pool-strip")).not.toBeInTheDocument();
    const bindButtons = screen.getAllByRole("button", { name: "Bind" });
    expect(bindButtons).toHaveLength(3);

    await user.click(bindButtons[2]!);
    const dialog = screen.getByRole("dialog", { name: "Bind Comma workspace" });
    await user.click(
      within(dialog).getByRole("button", { name: "Send binding invite" })
    );
    expect(bindComma).toHaveBeenCalledWith("usr_unbound", "wen@acme.test");
  });

  it("hides the column from admins while the org does not have Team Workspaces", () => {
    renderMembers({
      ...legacyOrgFixtureRaw,
      team_workspace_pool: {
        ...legacyOrgFixtureRaw.team_workspace_pool,
        team_workspaces_enabled: false,
      },
    });

    expect(
      screen.queryByRole("columnheader", { name: "Team workspace" })
    ).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Bind" })).not.toBeInTheDocument();
  });

  it("does not show members the column before anything exists", () => {
    const { granted_credits, used_credits, remaining_credits, ...memberPool } =
      legacyOrgFixtureRaw.team_workspace_pool;
    void [granted_credits, used_credits, remaining_credits];
    renderMembers({
      ...legacyOrgFixtureRaw,
      viewer: t3NonAdminFixtureRaw.viewer,
      team_workspace_pool: memberPool,
    });

    expect(
      screen.queryByRole("columnheader", { name: "Team workspace" })
    ).not.toBeInTheDocument();
  });
});

describe("MembersPage pool without purchased seats", () => {
  const directPool = {
    ...t3AdminFixtureRaw.team_workspace_pool,
    purchased_seats: 0,
    over_purchased_seats: false,
    granted_credits: 8_000_000_000,
    used_credits: 0,
    remaining_credits: 8_000_000_000,
  };

  it("shows admins the pool total without a seat formula", () => {
    renderMembers({ ...t3AdminFixtureRaw, team_workspace_pool: directPool });

    const strip = screen.getByTestId("bft-team-pool-strip");
    expect(within(strip).getByText("8,000,000 credits active")).toBeInTheDocument();
    expect(within(strip).queryByText(/seat/)).not.toBeInTheDocument();
  });

  it("shows the pool total, not a wrong seat formula, when seats do not add up", () => {
    // 6 seats at $80 plus a prepaid pack: $480 + $2,000.
    renderMembers({
      ...t3AdminFixtureRaw,
      team_workspace_pool: {
        ...directPool,
        purchased_seats: 6,
        granted_credits: 2_480_000_000,
        remaining_credits: 2_480_000_000,
      },
    });

    const strip = screen.getByTestId("bft-team-pool-strip");
    expect(within(strip).getByText("2,480,000 credits active")).toBeInTheDocument();
    expect(within(strip).queryByText(/×/)).not.toBeInTheDocument();
  });

  it("shows members no seat count", () => {
    const { granted_credits, used_credits, remaining_credits, ...memberPool } =
      directPool;
    void [granted_credits, used_credits, remaining_credits];
    renderMembers({ ...t3NonAdminFixtureRaw, team_workspace_pool: memberPool });

    const strip = screen.getByTestId("bft-team-pool-strip");
    expect(within(strip).queryByText(/seat/)).not.toBeInTheDocument();
    // Other members' bindings stay hidden from a member.
    expect(screen.queryByText("Not bound")).not.toBeInTheDocument();
  });
});
