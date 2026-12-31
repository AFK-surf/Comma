import userEvent from "@testing-library/user-event";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { render, screen } from "@comma/test-utils/render";
import { SettingsPanel } from "@comma/ui/components/settings-panel";
import type { BillingPlan } from "@comma/core-client";
import { describe, expect, it, vi } from "vitest";
import { useUsageBillingCategory } from "../useUsageBillingCategory";

const hostedSubscriptionPlan: BillingPlan = {
  plan_key: "comma_pro_plus:1:month",
  package_code: "comma_pro_plus",
  package_version: "1",
  name: "Comma Pro Plus",
  currency: "usd",
  amount_minor: 8000,
  grant_credits: 100_000_000,
  mode: "subscription",
  billing_period: "month",
};

function BillingHarness() {
  const category = useUsageBillingCategory(true);
  return (
    <>
      <SettingsPanel sections={[...category.sections]} title={category.label} />
      {category.overlay}
    </>
  );
}

function renderBilling(
  plans: BillingPlan[],
  summary: Record<string, unknown> = {},
  calls: (name: string, params: unknown) => unknown = () => null
) {
  const core = createScriptedCore({
    values: (topic) => {
      if (topic.topic === "workspace") {
        return {
          status: "ready",
          workspace: { id: "ws-1", name: "Personal" },
        };
      }
      if (topic.topic === "billing") {
        return {
          status: "ready",
          workspace: { id: "ws-1", name: "Personal" },
          plans,
          summary: {
            current_credits: 12_000_000,
            active_grants: [],
            ...summary,
          },
          allowance: null,
        };
      }
      return undefined;
    },
    calls,
  });
  return render(core.wrap(<BillingHarness />));
}

const personalPlan: BillingPlan = {
  plan_key: "comma_personal_monthly_v1",
  package_code: "comma_personal",
  package_version: "2026-12-monthly",
  name: "Comma Personal",
  currency: "usd",
  amount_minor: 990,
  grant_credits: 80_000_000,
  grant_period: "current_period",
  mode: "subscription",
  billing_period: "month",
  apple_product_id: null,
};

const personalV2Plan: BillingPlan = {
  ...personalPlan,
  plan_key: "comma_personal_monthly_v2",
  package_version: "v2",
  grant_credits: 10_000_000,
};

describe("useUsageBillingCategory with the monthly personal catalog", () => {
  it("opens balance details without adding a settings row", async () => {
    const { container } = renderBilling([personalV2Plan]);
    const details = await screen.findByRole("button", { name: "View details" });
    const rowCount = container.querySelectorAll('[data-slot="settings-row"]').length;

    await userEvent.click(details);

    expect(
      await screen.findByRole("dialog", { name: "Credit balance details" })
    ).toBeVisible();
    expect(container.querySelectorAll('[data-slot="settings-row"]')).toHaveLength(
      rowCount
    );
  });

  it("saves a decimal auto top-up threshold as whole microcredits", async () => {
    const packVersion = "permanent-pack-v1";
    const saved = {
      enabled: true,
      threshold_credits: 1_000,
      pack_version: packVersion,
      monthly_cap_credits: 10_000_000,
    };
    const calls = vi.fn((name: string, _params: unknown) =>
      name === "billing.getAutoTopup" ? saved : { ...saved, threshold_credits: 2_010 }
    );
    renderBilling(
      [
        {
          ...personalV2Plan,
          name: "10,000 credits",
          plan_key: "credits-10",
          package_code: "comma_credits",
          package_version: packVersion,
          mode: "payment",
          grant_period: "permanent",
          amount_minor: 1_000,
        },
      ],
      {},
      calls
    );

    await userEvent.click(await screen.findByRole("button", { name: "Manage" }));
    const threshold = await screen.findByRole("spinbutton", {
      name: "Trigger threshold (credits)",
    });
    await userEvent.clear(threshold);
    await userEvent.type(threshold, "2.01");
    const save = screen.getByRole("button", { name: "Save" });
    expect(save).toBeEnabled();
    await userEvent.click(save);

    expect(calls).toHaveBeenCalledWith("billing.setAutoTopup", {
      workspace: "ws-1",
      settings: { ...saved, threshold_credits: 2_010 },
    });
  });

  it("shows the Personal v2 allowance and DeepSeek Flash value", async () => {
    renderBilling([
      personalV2Plan,
      { ...hostedSubscriptionPlan, grant_credits: 10_000_000 },
    ]);

    expect(
      await screen.findByText(
        "$9.90 / month + tax · 10,000 credits / month · DeepSeek Flash at 0.125× (up to $80)"
      )
    ).toBeVisible();
    expect(
      screen.getByText("$80.00 / month + tax · 10,000 credits ($10) every month")
    ).toBeVisible();
  });

  it("explains the new cycle and which credits stay before a paid upgrade", async () => {
    renderBilling(
      [personalV2Plan, hostedSubscriptionPlan],
      {
        active_subscription: {
          package_code: personalV2Plan.package_code,
          package_version: personalV2Plan.package_version,
          status: "active",
          source_id: "sub_personal",
          provider: "stripe",
          plan: personalV2Plan,
        },
      },
      (name) =>
        name === "billing.previewChange"
          ? {
              request: "upgrade-quote",
              preview: {
                effect: "upgrade",
                amount_minor: 8000,
                currency: "usd",
                proration_date: 1_798_761_600,
                current_price_id: "price_personal",
                period_end: 1_798_761_600,
              },
            }
          : null
    );

    await userEvent.click(await screen.findByRole("button", { name: "Change plan" }));

    expect(
      await screen.findByRole("dialog", { name: "Switch to Comma Pro Plus?" })
    ).toHaveAccessibleDescription(
      "Pay $80.00 now to start a new monthly billing cycle today. After payment, remaining subscription credits from your current cycle are replaced with the full new plan allowance (credit packs and welcome credits stay). Any scheduled downgrade is cancelled."
    );
  });

  it("shows the plan's price before tax and its credits, with no period switch and no credit packs", async () => {
    renderBilling([personalPlan]);

    expect(
      await screen.findByText("$9.90 / month + tax · 80,000 credits ($80) every month")
    ).toBeVisible();
    expect(screen.getByRole("button", { name: "Subscribe" })).toBeVisible();
    expect(
      screen.queryByRole("group", { name: "Billing period" })
    ).not.toBeInTheDocument();
    expect(screen.queryByText("Buy credits")).not.toBeInTheDocument();
    expect(screen.queryByText("No credit packs available.")).not.toBeInTheDocument();
  });

  it("offers a neutral plan change and omits the quarterly team-seat purchase", async () => {
    renderBilling([personalPlan, hostedSubscriptionPlan], {
      active_subscription: {
        package_code: personalPlan.package_code,
        package_version: personalPlan.package_version,
        status: "active",
        source_id: "sub_personal",
        provider: "stripe",
        plan: personalPlan,
      },
    });

    expect(await screen.findByRole("button", { name: "Change plan" })).toBeEnabled();
    expect(screen.queryByText("Comma for Teams")).not.toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "Buy seats" })).not.toBeInTheDocument();
  });

  it("keeps an annual subscriber's plan, renewal and portal when only the monthly plan is sold", async () => {
    const annual: BillingPlan = {
      ...hostedSubscriptionPlan,
      plan_key: "comma_pro:1:year",
      package_code: "comma_pro",
      name: "Comma Pro",
      amount_minor: 19_200,
      billing_period: "year",
    };
    renderBilling([personalPlan], {
      active_subscription: {
        package_code: "comma_pro",
        package_version: "1",
        status: "active",
        source_id: "sub_annual",
        provider: "stripe",
        plan: annual,
        source_metadata: {
          cancel_at_period_end: false,
          current_period_end: 1_798_761_600,
        },
      },
    });

    expect(await screen.findByText("Comma Pro")).toBeVisible();
    expect(screen.getByText("$192.00 / year · Active")).toBeVisible();
    expect(screen.getByRole("button", { name: "Manage" })).toBeEnabled();
    expect(screen.getByRole("button", { name: "Cancel auto-renewal" })).toBeEnabled();
    // Nothing on sale shares its period: no list of plans, and no empty one.
    expect(screen.queryByText("Subscription plans")).not.toBeInTheDocument();
    expect(
      screen.queryByText("No subscription plans available.")
    ).not.toBeInTheDocument();
  });

  it("offers a monthly subscriber to a plan no longer sold no switch the server would refuse", async () => {
    renderBilling([personalPlan], {
      active_subscription: {
        package_code: hostedSubscriptionPlan.package_code,
        package_version: hostedSubscriptionPlan.package_version,
        status: "active",
        source_id: "sub_legacy",
        provider: "stripe",
        plan: hostedSubscriptionPlan,
        source_metadata: {
          cancel_at_period_end: false,
          current_period_end: 1_798_761_600,
        },
      },
    });

    expect(await screen.findByText("Comma Pro Plus")).toBeVisible();
    expect(screen.getByRole("button", { name: "Manage" })).toBeEnabled();
    expect(screen.getByRole("button", { name: "Cancel auto-renewal" })).toBeEnabled();
    expect(screen.getByText("Change plan")).toBeVisible();
    expect(
      screen.getByText(
        "This plan is no longer sold. To move to a current plan, cancel renewal and subscribe again after this period ends."
      )
    ).toBeVisible();
    expect(screen.queryByText("Subscription plans")).not.toBeInTheDocument();
    expect(
      screen.queryByRole("button", { name: /Upgrade to|Downgrade to|Subscribe/u })
    ).toBeNull();
  });

  it("previews an in-place upgrade from a retired monthly plan", async () => {
    const legacy = { ...hostedSubscriptionPlan, plan_key: "staging_pro_plus_v1" };
    const ultra = {
      ...hostedSubscriptionPlan,
      plan_key: "staging_ultra_monthly_2027_01",
      package_code: "comma_ultra",
      package_version: "2027-01-monthly",
      name: "Comma Ultra",
      amount_minor: 50000,
      grant_credits: 500_000_000,
    };
    const calls: string[] = [];
    renderBilling(
      [ultra],
      {
        active_subscription: {
          package_code: legacy.package_code,
          package_version: legacy.package_version,
          status: "active",
          source_id: "sub_retired",
          provider: "stripe",
          plan: legacy,
        },
      },
      (name) => {
        calls.push(name);
        if (name === "billing.previewChange")
          return {
            request: "upgrade-quote",
            preview: {
              effect: "upgrade",
              amount_minor: 50000,
              currency: "usd",
              proration_date: 1_798_761_600,
              current_price_id: "price_legacy",
              period_end: 1_798_761_600,
            },
          };
        return null;
      }
    );

    await userEvent.click(await screen.findByRole("button", { name: "Upgrade" }));
    expect(
      await screen.findByRole("dialog", { name: "Switch to Comma Ultra?" })
    ).toBeVisible();
    expect(calls).toContain("billing.previewChange");
    expect(calls).not.toContain("billing.checkout");
  });

  it("keeps the expiry of packs bought before once packs are no longer sold", async () => {
    renderBilling([personalPlan], {
      active_grants: [
        {
          id: "grant_pack",
          package_code: "comma_addon_4m",
          package_version: "1",
          original_credits: 4_000_000,
          remaining_credits: 2_000_000,
          valid_from: "2026-12-02T00:00:00Z",
          expires_at: "2027-01-01T00:00:00Z",
          source_type: "stripe_checkout",
          source_id: "cs_pack",
        },
      ],
    });

    await userEvent.click(await screen.findByRole("button", { name: "View details" }));
    expect(await screen.findByText("Purchased credits expire")).toBeVisible();
    expect(screen.getByText("2027-01-01 00:00 UTC")).toBeVisible();
    expect(screen.queryByText("Buy credits")).not.toBeInTheDocument();
  });
});

describe("useUsageBillingCategory in a team workspace", () => {
  it("shows each allowance fact as its own segment", async () => {
    const { container } = renderBilling([], {
      managed_by_org: true,
      org_name: "Acme",
      team_pool: {
        org_name: "Acme",
        purchased_seats: 5,
        pool_total_credits: 100_000_000,
        pool_used_credits: 40_000_000,
        pool_remaining_credits: 60_000_000,
        member_cap_credits: 20_000_000,
        member_used_credits: 5_000_000,
        member_remaining_credits: 15_000_000,
        period_end: "2026-12-31T00:00:00Z",
      },
    });
    expect(await screen.findByText("Managed by Acme")).toBeVisible();
    const facts = [...container.querySelectorAll('[data-slot="team-usage-facts"]')].map(
      (row) => [...row.children].map((fact) => fact.textContent)
    );
    expect(facts).toEqual([
      ["$15 remaining", expect.stringMatching(/^Resets /u)],
      [
        "5 purchased seats",
        "$60 remaining in pool",
        expect.stringMatching(/^Resets /u),
      ],
    ]);
  });
});

describe("useUsageBillingCategory in a team workspace funded without seats", () => {
  it("shows no seat count when the org bought no seats", async () => {
    const { container } = renderBilling([], {
      managed_by_org: true,
      org_name: "Acme",
      team_pool: {
        org_name: "Acme",
        purchased_seats: 0,
        pool_total_credits: 100_000_000,
        pool_used_credits: 40_000_000,
        pool_remaining_credits: 60_000_000,
        member_cap_credits: 20_000_000,
        member_used_credits: 5_000_000,
        member_remaining_credits: 15_000_000,
        period_end: "2026-12-31T00:00:00Z",
      },
    });
    expect(await screen.findByText("Managed by Acme")).toBeVisible();
    const facts = [...container.querySelectorAll('[data-slot="team-usage-facts"]')].map(
      (row) => [...row.children].map((fact) => fact.textContent)
    );
    expect(facts[1]).toEqual([
      "$60 remaining in pool",
      expect.stringMatching(/^Resets /u),
    ]);
  });
});

describe("useUsageBillingCategory in a team workspace past the member's soft cap", () => {
  it("says how far past the cap, the period's dates and the pool's prepaid credits", async () => {
    const { container } = renderBilling([], {
      managed_by_org: true,
      org_name: "Acme",
      current_credits: 0,
      team_pool: {
        org_name: "Acme",
        pool_total_credits: 100_000_000,
        pool_used_credits: 40_000_000,
        pool_remaining_credits: 60_000_000,
        pool_prepaid_credits: 25_000_000,
        member_cap_credits: 50_000_000,
        member_used_credits: 65_000_000,
        member_remaining_credits: 0,
        period_start: "2026-11-18T00:00:00Z",
        period_end: "2026-12-18T00:00:00Z",
      },
    });
    expect(await screen.findByText("Managed by Acme")).toBeVisible();
    // The real amount used, not a clamped one.
    expect(screen.getAllByText("$65 / $50").length).toBeGreaterThan(0);
    const facts = [...container.querySelectorAll('[data-slot="team-usage-facts"]')].map(
      (row) => [...row.children].map((fact) => fact.textContent)
    );
    expect(facts).toEqual([
      ["$15 over cap", "Period Nov 18, 2026 – Dec 18, 2026"],
      [
        "$60 remaining in pool",
        "Includes $25 prepaid",
        expect.stringMatching(/^Resets /u),
      ],
    ]);
  });
});

describe("useUsageBillingCategory in a team workspace with an empty pool", () => {
  it("says the shared pool has no credits instead of leaving the section out", async () => {
    renderBilling([], {
      managed_by_org: true,
      org_name: "Acme",
      current_credits: 0,
      team_pool: {
        org_name: "Acme",
        pool_total_credits: 0,
        pool_used_credits: 0,
        pool_remaining_credits: 0,
        member_cap_credits: 80_000_000,
        member_used_credits: 0,
        member_remaining_credits: 80_000_000,
        effective_remaining_credits: 0,
      },
    });
    expect(await screen.findByText("Organization shared pool")).toBeVisible();
    expect(screen.getByText("No credits in the shared pool")).toBeVisible();
  });
});

describe("useUsageBillingCategory subscription credit expiry", () => {
  it("shows the expiry of a positive-balance redeem_subscription_cycle grant and ignores exhausted earlier grants", async () => {
    renderBilling([], {
      current_credits: 59_636_846,
      active_grants: [
        {
          id: "grant_old_exhausted",
          package_code: "comma_pro",
          package_version: "1",
          original_credits: 20_000_000,
          remaining_credits: 0,
          valid_from: "2026-11-15T00:00:00Z",
          expires_at: "2026-12-15T00:00:00Z",
          source_type: "subscription_cycle",
          source_id: "cycle_old",
        },
        {
          id: "grant_new_redeem",
          package_code: "comma_pro_plus",
          package_version: "1",
          original_credits: 60_000_000,
          remaining_credits: 59_636_846,
          valid_from: "2026-12-01T00:00:00Z",
          expires_at: "2027-01-01T12:00:00Z",
          source_type: "redeem_subscription_cycle",
          source_id: "cycle_new",
        },
      ],
    });

    await userEvent.click(await screen.findByRole("button", { name: "View details" }));
    expect(
      await screen.findByText(/Subscription credits expire Jan 1, 2027/u)
    ).toBeVisible();
    expect(screen.queryByText(/Dec 15, 2026/u)).not.toBeInTheDocument();
  });

  it("omits subscription credit expiry when all subscription cycle grants are exhausted", async () => {
    renderBilling([], {
      current_credits: 0,
      active_grants: [
        {
          id: "grant_exhausted",
          package_code: "comma_pro",
          package_version: "1",
          original_credits: 20_000_000,
          remaining_credits: 0,
          valid_from: "2026-11-15T00:00:00Z",
          expires_at: "2026-12-15T00:00:00Z",
          source_type: "subscription_cycle",
          source_id: "cycle_old",
        },
      ],
    });

    await userEvent.click(await screen.findByRole("button", { name: "View details" }));
    expect(await screen.findByText("Subscription credits")).toBeVisible();
    expect(screen.queryByText(/Subscription credits expire/u)).not.toBeInTheDocument();
  });
});
