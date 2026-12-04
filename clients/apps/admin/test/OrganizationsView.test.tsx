import { screen, within } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { beforeEach, expect, it, vi } from "vitest";
import type {
  AdminApiShape,
  AdminOrganization,
  AdminOrganizationDetail,
  GrantOrganizationPoolInput,
} from "../src/adminApi";
import { makeOrganizationsModel } from "../src/OrganizationsModel";
import { OrganizationsView } from "../src/OrganizationsView";
import { TestClock } from "effect/testing";
import {
  mountModel,
  ok,
  onTestClock,
  pending,
  refuse,
  review,
  settle,
} from "./support";

const usd = (amount: number) => amount * 1_000_000;
const now = Date.parse("2026-12-04T12:00:00Z");
const grantId = "7d3c2a91-4b8e-4f0a-9c1d-2e5f6a7b8c90";

const acme: AdminOrganization = {
  id: "org_acme",
  slug: "acme-robotics",
  name: "Acme Robotics",
  status: "active",
  salix_tenant_id: "tnt_acme",
  billing_account_id: "ba_acme",
  inserted_at: "2026-06-12T09:00:00Z",
  counts: { members: 42, active_bindings: 31, pending_bindings: 3 },
  team_workspaces_visibility: {
    enabled: true,
    source: "org_allowlisted",
    config_managed: true,
  },
  billing: {
    billing_unavailable: false,
    org_billing_account_id: "ba_acme",
    account_error: null,
    mode: "team_pool",
    managed: false,
    purchased_seats: 0,
    legacy_unlimited: false,
  },
  pool: {
    exists: true,
    pool_billing_account_id: "ba_acme_pool",
    granted_credits: usd(500),
    used_credits: usd(184.25),
    remaining_credits: usd(315.75),
    period_start: "2026-12-01T00:00:00Z",
    period_end: "2027-01-01T00:00:00Z",
  },
};

const northwind: AdminOrganization = {
  ...acme,
  id: "org_northwind",
  slug: "northwind-labs",
  name: "Northwind Labs",
  billing: { ...acme.billing, mode: "paid_seats", managed: true, purchased_seats: 120 },
  pool: null,
};

const acmeDetail: AdminOrganizationDetail = {
  organization: {
    id: "org_acme",
    slug: "acme-robotics",
    name: "Acme Robotics",
    status: "active",
    salix_tenant_id: "tnt_acme",
    billing_account_id: "ba_acme",
    inserted_at: "2026-06-12T09:00:00Z",
    updated_at: "2026-11-30T10:00:00Z",
    cft_console_url: "https://cft.example.com/orgs/acme-robotics",
  },
  counts: { members: 42, active_bindings: 31, pending_bindings: 3, swarms: 6 },
  team_workspaces_visibility: {
    enabled: true,
    source: "org_allowlisted",
    config_managed: true,
  },
  billing: {
    billing_unavailable: false,
    org_billing_account_id: "ba_acme",
    account_error: null,
    mode: "team_pool",
    legacy_unlimited: false,
    coverage: null,
  },
  pool: {
    exists: true,
    pool_billing_account_id: "ba_acme_pool",
    org_billing_account_id: "ba_acme",
    credits_per_seat: usd(20),
    default_member_cap_credits: usd(40),
    granted_credits: usd(500),
    used_credits: usd(184.25),
    window_used_credits: null,
    remaining_credits: usd(315.75),
    period_start: "2026-12-01T00:00:00Z",
    period_end: "2027-01-01T00:00:00Z",
  },
  pool_windows: [
    {
      id: "win_jan",
      cycle_id: "cyc",
      window_index: 1,
      period_start: "2027-01-01T00:00:00Z",
      period_end: "2027-02-01T00:00:00Z",
      allocations: [
        {
          id: "alloc_jan",
          provider: "manual",
          payment_key: `comma_admin:${grantId}:2027-01`,
          command_id: grantId,
          status: "planned",
          delta_credits: usd(500),
          target_seats: 25,
          grant_id: null,
          voidable: true,
          inserted_at: "2026-11-02T03:10:00Z",
        },
      ],
    },
  ],
  pool_grant_batches: [
    {
      command_id: grantId,
      manual_ref_prefix: `comma_admin:${grantId}`,
      seats: 25,
      months_count: 3,
      first_month: "2026-12",
      last_month: "2027-02",
      status_counts: { active: 1, planned: 2 },
      voidable_months_count: 2,
      audit: {
        reason: "Design partner pilot",
        actor_email: "admin@example.com",
        outcome: "succeeded",
        issued_at: "2026-11-02T03:10:00Z",
      },
    },
  ],
  monthly_pool_grant_eligibility: { allowed: true, blocked_reason: null },
};

const pageOf = <T,>(data: T[], nextCursor?: string) =>
  ok({ data, hasMore: Boolean(nextCursor), ...(nextCursor ? { nextCursor } : {}) });

const noAudit = () => ok({ data: [], hasMore: false });

beforeEach(() => {
  window.history.replaceState(null, "", "/?section=organizations");
});

async function mountOrganizations(api: Partial<AdminApiShape>) {
  const view = mountModel(makeOrganizationsModel, {
    api: { listAuditEvents: vi.fn(noAudit), ...api },
  });
  view.render(<OrganizationsView model={view.model} />);
  await settle();
  return view;
}

async function openDetail(
  detail: AdminOrganizationDetail,
  api: Partial<AdminApiShape> = {}
) {
  window.history.replaceState(
    null,
    "",
    `/?section=organizations&org=${detail.organization.id}`
  );
  const getOrganization = vi.fn(() => ok(detail));
  const view = await mountOrganizations({ getOrganization, ...api });
  await onTestClock(view.runtime.runPromise(TestClock.setTime(now)));
  return { getOrganization, page: screen.getByTestId("admin-organization-page"), view };
}

it("lists Organizations, searches by the typed term, and loads the next page by cursor", async () => {
  const listOrganizations = vi.fn((options?: { cursor?: string; query?: string }) =>
    options?.cursor
      ? pageOf([northwind])
      : options?.query
        ? pageOf([acme])
        : pageOf([acme], "cursor_2")
  );
  await mountOrganizations({ listOrganizations });
  const table = screen.getByRole("table", { name: "Organizations" });
  expect(within(table).getByText("Acme Robotics")).toBeTruthy();
  expect(within(table).getByText("Team pool")).toBeTruthy();
  expect(within(table).getByText("Org allowlisted")).toBeTruthy();
  expect(within(table).getByText("$315.75")).toBeTruthy();

  const user = userEvent.setup({ delay: null });
  await user.click(screen.getByRole("button", { name: "Load more" }));
  await settle();
  expect(listOrganizations).toHaveBeenLastCalledWith({ cursor: "cursor_2", limit: 25 });
  expect(within(table).getByText("Northwind Labs")).toBeTruthy();
  expect(within(table).getByText("Paid seats")).toBeTruthy();

  await user.type(
    screen.getByRole("searchbox", { name: "Search Organizations" }),
    "acme{Enter}"
  );
  await settle();
  expect(listOrganizations).toHaveBeenLastCalledWith({ limit: 25, query: "acme" });
});

it("shows CFT unreachable as an error with a retry, never as an empty list", async () => {
  const listOrganizations = vi
    .fn()
    .mockReturnValueOnce(refuse(503, "bft_subsystem_unavailable"))
    .mockReturnValueOnce(pageOf([acme]));
  await mountOrganizations({ listOrganizations });
  expect(screen.getByText("Organizations couldn’t be loaded")).toBeTruthy();
  expect(screen.getByRole("alert").textContent).toBe(
    "Comma for Teams is unavailable. Try again later."
  );
  expect(screen.queryByText("No Organizations")).toBeNull();

  await userEvent
    .setup({ delay: null })
    .click(screen.getByRole("button", { name: "Retry" }));
  await settle();
  expect(screen.getByText("Acme Robotics")).toBeTruthy();
});

it("shows identity, read-only Team Workspace visibility, the pool and its grants, and no tenant management", async () => {
  const { page, view } = await openDetail(acmeDetail);
  expect(within(page).getByRole("heading", { name: "Acme Robotics" })).toBeTruthy();
  expect(within(page).getByText("Org allowlisted")).toBeTruthy();
  expect(within(page).getByText(/Set in config\.json/)).toBeTruthy();
  expect(within(page).getByText("$315.75")).toBeTruthy();
  // No current-window usage reads as a dash, not as zero.
  const windowUsed = within(page).getByText("Used in this window").closest("div");
  expect(windowUsed?.textContent).toContain("—");
  expect(
    within(page)
      .getByRole("link", { name: /Open CFT Console/ })
      .getAttribute("href")
  ).toBe("https://cft.example.com/orgs/acme-robotics");

  await userEvent
    .setup({ delay: null })
    .click(within(page).getByRole("button", { name: "Open in Dedicated Runtimes" }));
  expect(view.links.openCmftOrganization).toHaveBeenCalledWith("org_acme");

  const buttons = within(page)
    .getAllByRole("button")
    .map((button) => button.textContent ?? "");
  for (const forbidden of [/invite/i, /remove/i, /role/i, /rename/i, /member cap/i])
    expect(buttons.some((label) => forbidden.test(label))).toBe(false);
  expect(within(page).getByText("Operations on this Organization")).toBeTruthy();
});

it("warns of legacy unlimited, account errors and paid coverage, and blocks the grant", async () => {
  await openDetail({
    ...acmeDetail,
    billing: {
      ...acmeDetail.billing,
      mode: "legacy_unlimited",
      legacy_unlimited: true,
      account_error: "org_billing_account_mismatch",
    },
    monthly_pool_grant_eligibility: {
      allowed: false,
      blocked_reason: "org_billing_account_mismatch",
    },
  });
  const page = screen.getByTestId("admin-organization-page");
  expect(within(page).getByText("Legacy unlimited")).toBeTruthy();
  expect(
    within(page).getByText(/doesn’t check out \(org_billing_account_mismatch\)/, {
      selector: "output span",
    })
  ).toBeTruthy();
  expect(
    within(page)
      .getByRole("button", { name: "Grant monthly pool…" })
      .hasAttribute("disabled")
  ).toBe(true);
});

it("names paid coverage as the reason a grant is blocked", async () => {
  await openDetail({
    ...acmeDetail,
    billing: { ...acmeDetail.billing, mode: "paid_seats" },
    monthly_pool_grant_eligibility: {
      allowed: false,
      blocked_reason: "org_has_paid_coverage",
    },
  });
  const page = screen.getByTestId("admin-organization-page");
  expect(within(page).getByText("Paid seats")).toBeTruthy();
  expect(
    within(page).getByText(/paid coverage\. Paid seats fund its pool/)
  ).toBeTruthy();
});

type User = ReturnType<typeof userEvent.setup>;

/** Opens the grant form and fills it; the first month starts as the current UTC month. */
async function fillGrant(
  user: User,
  page: HTMLElement,
  seats: string,
  months?: string
) {
  await user.click(within(page).getByRole("button", { name: "Grant monthly pool…" }));
  await settle();
  const drawer = screen.getByRole("dialog", { name: "Grant monthly pool" });
  expect(within(drawer).getByRole("textbox", { name: /^First month/ })).toHaveValue(
    "2026-12"
  );
  await user.type(within(drawer).getByRole("textbox", { name: /^Seats/ }), seats);
  if (months !== undefined) {
    const field = within(drawer).getByRole("textbox", { name: /^Months/ });
    await user.clear(field);
    await user.type(field, months);
  }
  await settle();
  return drawer;
}

const grantDrawer = () => screen.queryByRole("dialog", { name: "Grant monthly pool" });

async function openGrantReview(user: User) {
  await user.click(screen.getByRole("button", { name: "Review grant…" }));
  await settle();
}

it("previews a monthly grant, confirms the exact phrase, and sends only the business intent", async () => {
  const grant = pending<Awaited<ReturnType<typeof okGrant>>>();
  const grantOrganizationPool = vi.fn(
    (_orgId: string, _input: GrantOrganizationPoolInput) => grant.effect
  );
  const { getOrganization, page } = await openDetail(acmeDetail, {
    grantOrganizationPool,
  });
  const user = userEvent.setup({ delay: null });
  const drawer = await fillGrant(user, page, "25", "3");

  const preview = within(drawer).getByRole("region", { name: "Preview" });
  expect(preview.textContent).toContain("$500.00");
  expect(preview.textContent).toContain("$1,500.00");
  const phrase = "grant-org-monthly-pool:acme-robotics:2026-12:3:25";
  expect(preview.textContent).toContain(phrase);

  await openGrantReview(user);
  const dialog = screen.getByRole("dialog", { name: "Grant monthly pool?" });
  await user.click(within(dialog).getByRole("textbox", { name: "Reason" }));
  await user.paste("Design partner renewal");
  // A wrong phrase does not send.
  const typed = within(dialog).getByRole("textbox", {
    name: `Type “${phrase}” to confirm`,
  });
  await user.click(typed);
  await user.paste("grant-org-monthly-pool:acme-robotics:2026-12:3:24");
  await user.click(within(dialog).getByRole("button", { name: "Confirm" }));
  await settle();
  expect(grantOrganizationPool).not.toHaveBeenCalled();

  await user.clear(typed);
  await user.paste(phrase);
  await user.click(within(dialog).getByRole("button", { name: "Confirm" }));
  await settle();
  expect(grantOrganizationPool).toHaveBeenCalledTimes(1);
  const [orgId, input] = grantOrganizationPool.mock.calls[0]!;
  expect(orgId).toBe("org_acme");
  expect(Object.keys(input).toSorted()).toEqual([
    "confirmation",
    "idempotencyKey",
    "months",
    "reason",
    "seats",
    "startMonth",
  ]);
  expect(input).toMatchObject({
    confirmation: phrase,
    months: 3,
    reason: "Design partner renewal",
    seats: 25,
    startMonth: "2026-12",
  });

  grant.succeed(await okGrant());
  await settle();
  expect(grantDrawer()).toBeNull();
  expect(
    within(page).getByText(
      "Granted 25 seats for 3 months from Dec 2026: $500.00 each month."
    )
  ).toBeTruthy();
  expect(getOrganization).toHaveBeenCalledTimes(2);
});

it("refuses a first month past billing's lead in the form", async () => {
  const { page } = await openDetail(acmeDetail);
  const user = userEvent.setup({ delay: null });
  const drawer = await fillGrant(user, page, "5");
  const start = within(drawer).getByRole("textbox", { name: /^First month/ });
  await user.clear(start);
  await user.type(start, "2029-01");
  await settle();
  expect(
    within(drawer).getByText("The first month can’t be after 2028-12.")
  ).toBeTruthy();
  expect(within(drawer).getByRole("button", { name: "Review grant…" })).toBeDisabled();
});

it("keeps the form behind the review: Escape and Cancel return to the draft", async () => {
  const { page } = await openDetail(acmeDetail);
  const user = userEvent.setup({ delay: null });
  await fillGrant(user, page, "25", "3");
  await openGrantReview(user);
  expect(screen.getByRole("dialog", { name: "Grant monthly pool?" })).toBeTruthy();
  expect(grantDrawer()).toBeNull();

  await user.keyboard("{Escape}");
  await settle();
  expect(screen.queryByRole("dialog", { name: "Grant monthly pool?" })).toBeNull();
  const drawer = grantDrawer()!;
  expect(within(drawer).getByRole("textbox", { name: /^Seats/ })).toHaveValue("25");
  expect(within(drawer).getByRole("textbox", { name: /^Months/ })).toHaveValue("3");

  await openGrantReview(user);
  await user.click(
    within(screen.getByRole("dialog", { name: "Grant monthly pool?" })).getByRole(
      "button",
      { name: "Cancel" }
    )
  );
  await settle();
  expect(within(grantDrawer()!).getByRole("textbox", { name: /^Seats/ })).toHaveValue(
    "25"
  );
});

it("retries a grant whose outcome is unknown with the same key", async () => {
  let tries = 0;
  const grantOrganizationPool = vi.fn(
    (_orgId: string, _input: GrantOrganizationPoolInput) =>
      (tries += 1) === 1 ? refuse(503, "billing_unavailable") : ok(okGrantValue)
  );
  const { page } = await openDetail(acmeDetail, { grantOrganizationPool });
  const user = userEvent.setup({ delay: null });
  await fillGrant(user, page, "25", "3");
  await openGrantReview(user);
  await review(
    user,
    "Grant monthly pool?",
    "Renewal",
    "grant-org-monthly-pool:acme-robotics:2026-12:3:25"
  );
  const dialog = screen.getByRole("dialog", { name: "Grant monthly pool?" });
  expect(within(dialog).getByRole("alert").textContent).toBe(
    "Billing is unavailable. Try again later."
  );
  await user.click(within(dialog).getByRole("button", { name: "Confirm" }));
  await settle();
  const keys = grantOrganizationPool.mock.calls.map(
    ([, input]) => input.idempotencyKey
  );
  expect(keys).toHaveLength(2);
  expect(keys[1]).toBe(keys[0]);
  expect(within(page).getByText(/Granted 25 seats/)).toBeTruthy();
});

it("gives a grant the server refused a new key for the next try", async () => {
  const grantOrganizationPool = vi.fn(
    (_orgId: string, _input: GrantOrganizationPoolInput) =>
      refuse(409, "month_already_funded")
  );
  const { page } = await openDetail(acmeDetail, { grantOrganizationPool });
  const user = userEvent.setup({ delay: null });
  await fillGrant(user, page, "10");
  await openGrantReview(user);
  await review(
    user,
    "Grant monthly pool?",
    "Renewal",
    "grant-org-monthly-pool:acme-robotics:2026-12:12:10"
  );
  const dialog = screen.getByRole("dialog", { name: "Grant monthly pool?" });
  expect(within(dialog).getByRole("alert").textContent).toBe(
    "One of these months is already funded. Choose months that have no grant."
  );
  await user.click(within(dialog).getByRole("button", { name: "Confirm" }));
  await settle();
  // Reopened from the form after Cancel, the review keeps the newest key.
  await user.click(within(dialog).getByRole("button", { name: "Cancel" }));
  await settle();
  await openGrantReview(user);
  await review(
    user,
    "Grant monthly pool?",
    "Renewal",
    "grant-org-monthly-pool:acme-robotics:2026-12:12:10"
  );
  const keys = grantOrganizationPool.mock.calls.map(
    ([, input]) => input.idempotencyKey
  );
  expect(keys).toHaveLength(3);
  expect(new Set(keys).size).toBe(3);

  // Changed values are another grant.
  await user.click(
    within(screen.getByRole("dialog", { name: "Grant monthly pool?" })).getByRole(
      "button",
      { name: "Cancel" }
    )
  );
  await settle();
  const seats = within(grantDrawer()!).getByRole("textbox", { name: /^Seats/ });
  await user.clear(seats);
  await user.type(seats, "11");
  await openGrantReview(user);
  await review(
    user,
    "Grant monthly pool?",
    "Renewal",
    "grant-org-monthly-pool:acme-robotics:2026-12:12:11"
  );
  const last = grantOrganizationPool.mock.calls.at(-1)![1];
  expect(last.seats).toBe(11);
  expect(keys).not.toContain(last.idempotencyKey);
});

const voidedMonth = (month: string) => ({
  allocation_id: `alloc_${month}`,
  month,
  status: "voided",
});

it("voids the future months of a grant after the exact phrase and reports what it voided", async () => {
  const voidOrganizationPoolGrant = vi.fn(() =>
    ok({
      command_id: "c0ffee00-0000-4000-8000-000000000000",
      grant_command_id: grantId,
      org_id: "org_acme",
      newly_voided: 2,
      voided: [voidedMonth("2027-01"), voidedMonth("2027-02")],
      preserved_active: [{ month: "2026-12" }],
    })
  );
  const listAuditEvents = vi.fn(noAudit);
  const { page } = await openDetail(acmeDetail, {
    listAuditEvents,
    voidOrganizationPoolGrant,
  });
  const user = userEvent.setup({ delay: null });
  await user.click(within(page).getByRole("button", { name: "Void 2 future months…" }));
  await settle();
  await review(
    user,
    "Void future months?",
    "Pilot ended early",
    `void-org-monthly-pool:acme-robotics:${grantId}`
  );
  expect(voidOrganizationPoolGrant).toHaveBeenCalledWith(
    "org_acme",
    grantId,
    expect.objectContaining({
      confirmation: `void-org-monthly-pool:acme-robotics:${grantId}`,
      reason: "Pilot ended early",
    })
  );
  expect(
    within(page).getByText("Voided 2 future months. 1 issued month stays.")
  ).toBeTruthy();
  expect(listAuditEvents).toHaveBeenCalledTimes(2);
  expect(listAuditEvents).toHaveBeenCalledWith(
    expect.objectContaining({ targetId: "org_acme", targetType: "organization" })
  );
});

it("reports the months a replayed void voided, and gives a refused void a new key", async () => {
  const voidOrganizationPoolGrant = vi
    .fn()
    .mockReturnValueOnce(refuse(409, "admin_command_already_failed"))
    .mockReturnValueOnce(
      // The same key replayed after its answer was lost: nothing new, every month it voided.
      ok({
        command_id: "c0ffee00-0000-4000-8000-000000000000",
        grant_command_id: grantId,
        org_id: "org_acme",
        newly_voided: 0,
        voided: [voidedMonth("2027-01"), voidedMonth("2027-02")],
        preserved_active: [],
      })
    );
  const { page } = await openDetail(acmeDetail, { voidOrganizationPoolGrant });
  const user = userEvent.setup({ delay: null });
  await user.click(within(page).getByRole("button", { name: "Void 2 future months…" }));
  await settle();
  const phrase = `void-org-monthly-pool:acme-robotics:${grantId}`;
  await review(user, "Void future months?", "Pilot ended early", phrase);
  const dialog = screen.getByRole("dialog", { name: "Void future months?" });
  expect(within(dialog).getByRole("alert").textContent).toBe(
    "This command already failed. Refresh the page and start a new one."
  );
  await user.click(within(dialog).getByRole("button", { name: "Confirm" }));
  await settle();
  const keys = voidOrganizationPoolGrant.mock.calls.map(
    ([, , metadata]) => (metadata as { idempotencyKey: string }).idempotencyKey
  );
  expect(keys[1]).not.toBe(keys[0]);
  expect(
    within(page).getByText("Voided 2 future months. 0 issued months stay.")
  ).toBeTruthy();
});

it("shows unread billing as unknown in the pool, grants and windows, not as none", async () => {
  await openDetail({
    ...acmeDetail,
    billing: {
      billing_unavailable: true,
      org_billing_account_id: null,
      account_error: null,
      mode: null,
      legacy_unlimited: null,
    },
    pool: null,
    pool_windows: [],
    pool_grant_batches: [],
    monthly_pool_grant_eligibility: {
      allowed: false,
      blocked_reason: "billing_unavailable",
    },
  });
  const page = screen.getByTestId("admin-organization-page");
  expect(within(page).getAllByText("Billing couldn’t be read")).toHaveLength(3);
  expect(within(page).queryByText("No shared pool yet")).toBeNull();
  expect(within(page).queryByText("No Admin grants")).toBeNull();
  expect(within(page).queryByText("No pool windows")).toBeNull();
});

it("shows an Organization billing can read with nothing granted as none", async () => {
  await openDetail({
    ...acmeDetail,
    pool: {
      ...acmeDetail.pool!,
      exists: false,
      granted_credits: 0,
      remaining_credits: 0,
    },
    pool_windows: [],
    pool_grant_batches: [],
  });
  const page = screen.getByTestId("admin-organization-page");
  expect(within(page).getByText("No shared pool yet")).toBeTruthy();
  expect(within(page).getByText("No Admin grants")).toBeTruthy();
  expect(within(page).getByText("No pool windows")).toBeTruthy();
  expect(within(page).queryByText("Billing couldn’t be read")).toBeNull();
});

it("reads the list again with its search after a command on an Organization", async () => {
  window.history.replaceState(null, "", "/?section=organizations");
  const listOrganizations = vi.fn(() => pageOf([acme]));
  const view = await mountOrganizations({
    getOrganization: vi.fn(() => ok(acmeDetail)),
    listOrganizations,
    voidOrganizationPoolGrant: vi.fn(() =>
      ok({
        command_id: "c0ffee00-0000-4000-8000-000000000000",
        grant_command_id: grantId,
        org_id: "org_acme",
        newly_voided: 2,
        voided: [voidedMonth("2027-01"), voidedMonth("2027-02")],
        preserved_active: [],
      })
    ),
  });
  const user = userEvent.setup({ delay: null });
  await user.type(
    screen.getByRole("searchbox", { name: "Search Organizations" }),
    "acme{Enter}"
  );
  await settle();
  await user.click(screen.getByRole("button", { name: "Open Acme Robotics" }));
  await settle();
  const page = screen.getByTestId("admin-organization-page");
  await user.click(within(page).getByRole("button", { name: "Void 2 future months…" }));
  await settle();
  await review(
    user,
    "Void future months?",
    "Pilot ended",
    `void-org-monthly-pool:acme-robotics:${grantId}`
  );
  const reads = listOrganizations.mock.calls.length;
  await user.click(within(page).getByRole("button", { name: "Organizations" }));
  await settle();
  expect(listOrganizations).toHaveBeenCalledTimes(reads + 1);
  expect(listOrganizations).toHaveBeenLastCalledWith({ limit: 25, query: "acme" });
  void view;
});

const okGrantValue = {
  command_id: grantId,
  org_id: "org_acme",
  seats: 25,
  credits_per_month: usd(500),
  start_month: "2026-12",
  months: 3,
  idempotent: false,
  allocations: [],
};

async function okGrant() {
  return okGrantValue;
}
