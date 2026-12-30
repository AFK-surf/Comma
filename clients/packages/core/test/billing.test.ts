import { CoreClient, topicKey, type Topic } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type {
  BillingGrant,
  BillingPlan,
  BillingSummary,
  BillingValue,
  CreditWarning,
} from "../src/contract.ts";
import {
  FakeHost,
  FakeStore,
  inProcessOpener,
  json,
  offline,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";
import { creditAllowance, creditWarning, planUsage } from "../src/billing.ts";
import { billingPlanSchema, billingSummarySchema } from "../src/comma/schemas.ts";

const WS = "ws-1";
const plansPath = "/v1/comma/billing/plans";
const summaryPath = (ws = WS) => `/v1/comma/workspaces/${ws}/billing/summary`;
const recordPath = (ws = WS) => `/v1/comma/workspaces/${ws}/billing/store/transactions`;
const plan = {
  plan_key: "monthly",
  package_code: "monthly",
  package_version: "v1",
  name: "Monthly",
  mode: "subscription",
  currency: "usd",
  amount_minor: 100,
  grant_credits: 1000,
};
it("keeps effective sale multipliers and optional held balance fields", () => {
  const multipliers = { "llm:*": "1" };
  expect(
    billingPlanSchema.parse({ ...plan, credit_multipliers: multipliers })
  ).toMatchObject({ credit_multipliers: multipliers });
  expect(billingPlanSchema.parse(plan).credit_multipliers).toBeUndefined();

  expect(
    billingSummarySchema.parse({
      ...summary(100_000),
      held_credits: "80000",
      available_credits: 20_000,
    })
  ).toMatchObject({ held_credits: 80_000, available_credits: 20_000 });
  expect(billingSummarySchema.parse(summary(100_000)).held_credits).toBeUndefined();
});

const back = { apiBase: "https://api.comma.test/", environment: "dev" };
const returnPage = (status: string) =>
  `https://api.comma.test/v1/comma/billing/stripe/checkout/return?environment=dev&status=${status}`;

function summary(remaining: number, id = "grant-1"): BillingSummary {
  return {
    billing_account_id: "billing-1",
    current_credits: remaining,
    active_grants: [
      {
        id,
        package_code: plan.package_code,
        package_version: plan.package_version,
        original_credits: plan.grant_credits,
        remaining_credits: remaining,
        valid_from: "2026-09-01T00:00:00Z",
        expires_at: null,
        source_type: "subscription_cycle",
        source_id: "cycle",
      },
    ],
  };
}

function setup(host = new FakeHost()) {
  host.api.on("GET", "/v1/comma/workspaces", {
    data: [
      { id: WS, group_id: "g-1", name: "Mine", status: "ready" },
      { id: "ws-2", group_id: "g-2", name: "Team", status: "ready" },
    ],
  });
  host.api.on("GET", plansPath, { data: [plan] });
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  const values = new Map<string, unknown>();
  const subscriptions = new Map<string, () => void>();
  const watch = <T>(topic: Topic) => {
    const key = topicKey(topic);
    subscriptions.set(
      key,
      client.subscribe(
        topic,
        (v) => values.set(key, v),
        (e) => values.set(key, { error: e.code })
      )
    );
    return () => values.get(key) as T;
  };
  const unwatch = (topic: Topic) => subscriptions.get(topicKey(topic))?.();
  core.observeSession(signedIn());
  return { host, core, client, time: host.time!, api: host.api, watch, unwatch };
}

function grant(
  id: string,
  original: number,
  remaining: number,
  source_type = "subscription_cycle"
): BillingGrant {
  return {
    id,
    package_code: plan.package_code,
    package_version: plan.package_version,
    original_credits: original,
    remaining_credits: remaining,
    valid_from: "2026-09-01T00:00:00Z",
    expires_at: "2026-10-01T00:00:00Z",
    source_type,
    source_id: "cycle",
  };
}

function usage(...grants: BillingGrant[]) {
  return planUsage({
    billing_account_id: "billing-1",
    current_credits: grants.reduce((sum, item) => sum + item.remaining_credits, 0),
    active_grants: grants,
  });
}

describe("credit allowance and warnings", () => {
  it.each([
    {
      name: "signup credits without a package",
      issued: {
        ...grant("signup", 200, 100, "comma_signup"),
        package_code: null,
        package_version: null,
      },
      plans: [],
      percent: 50,
    },
    {
      name: "credits from a retired package",
      issued: { ...grant("retired", 200, 20), package_code: "retired" },
      plans: [{ ...plan, mode: "subscription" as const }],
      percent: 10,
    },
    {
      name: "a v1 grant with a v2 catalog",
      issued: grant("v1", 200, 10),
      plans: [{ ...plan, mode: "subscription" as const, package_version: "v2" }],
      percent: 5,
    },
  ])("measures $name against the credits issued", ({ issued, plans, percent }) => {
    const value = {
      ...summary(issued.remaining_credits),
      active_grants: [issued],
    };
    expect(creditAllowance(value, plans)).toEqual({ total: 200, percent });
    expect(creditWarning(value, plans)).toEqual({ percent, threshold: percent });
  });

  it("does not show an allowance or warning for unlimited self-hosted credits with a signup grant", () => {
    const value = {
      ...summary(0),
      active_grants: [
        grant("selfhost", 0, 0, "selfhost"),
        grant("signup", 200, 0, "comma_signup"),
      ],
    };

    expect(creditAllowance(value, [])).toBeNull();
    expect(creditWarning(value, [])).toBeNull();
  });

  it("uses the matching plan only for grants whose original credits are absent", () => {
    const matchingPlan = { ...plan, mode: "subscription" as const };
    const value = {
      ...summary(250),
      active_grants: [
        { ...grant("legacy", 0, 250), original_credits: undefined },
        grant("prorated", 250, 0),
      ],
    };
    expect(creditAllowance(value, [matchingPlan])).toEqual({
      total: 1250,
      percent: 20,
    });
    expect(creditAllowance(value, [])).toBeNull();
    expect(
      creditAllowance({ ...summary(0), active_grants: [grant("zero", 0, 0)] }, [
        matchingPlan,
      ])
    ).toBeNull();
  });
});

describe("the plan's usage, as the menu-bar item shows it", () => {
  const plans: BillingPlan[] = [{ ...plan, mode: "subscription" }];

  it("counts the subscription cycle alone, so a spent signup grant hides nothing", () => {
    const cycle = summary(400);
    cycle.active_grants[0]!.expires_at = "2026-10-01T00:00:00Z";
    const withSignup: BillingSummary = {
      ...cycle,
      current_credits: 400 + 250,
      active_grants: [
        ...cycle.active_grants,
        {
          id: "signup",
          package_code: null,
          package_version: null,
          original_credits: 250,
          remaining_credits: 250,
          valid_from: "2026-08-01T00:00:00Z",
          expires_at: null,
          source_type: "comma_signup",
          source_id: null,
        },
      ],
    };
    expect(planUsage(withSignup)).toEqual({
      usedPercent: 60,
      resetsAt: "2026-10-01T00:00:00Z",
      ends: false,
      otherCredits: 250,
    });
    expect(creditAllowance(withSignup, plans)).toEqual({ total: 1250, percent: 52 });
  });

  it("counts an upgrade by the prorated credits it granted, not the new plan's allowance", () => {
    // A 20M plan upgraded to a 40M one with 14 of 30 days left: the cycle gains 40M × 14/30.
    expect(
      usage(
        grant("value", 20_000_000, 20_000_000),
        grant("upgrade", 18_666_667, 18_666_667)
      )?.usedPercent
    ).toBe(0);
    expect(
      usage(grant("value", 20_000_000, 0), grant("upgrade", 18_666_667, 3_866_667))
        ?.usedPercent
    ).toBe(90);
  });

  it("counts a redeemed code's cycle, and is unknown without a cycle or what it was issued with", () => {
    expect(
      usage(grant("redeemed", 1000, 250, "redeem_subscription_cycle"))
    ).toMatchObject({
      usedPercent: 75,
      otherCredits: 0,
    });
    expect(usage(grant("signup", 500, 500, "comma_signup"))).toBeNull();
    // An older server does not send what a grant was issued with: the menu shows the balance.
    expect(
      usage({ ...grant("cycle", 1000, 250), original_credits: undefined })
    ).toBeNull();
  });

  it("says a cancelled plan ends only when the cycle's credits last to the end of the period", () => {
    const cancelled = (expiresAt: string): BillingSummary => ({
      ...summary(1000),
      active_grants: [{ ...grant("cycle", 1000, 1000), expires_at: expiresAt }],
      active_subscription: {
        package_code: plan.package_code,
        package_version: plan.package_version,
        status: "active",
        source_id: "sub",
        source_metadata: {
          cancel_at_period_end: true,
          current_period_end: Date.parse("2027-09-01T00:00:00Z") / 1000,
        },
      },
    });
    expect(planUsage(cancelled("2027-09-01T00:00:00Z"))?.ends).toBe(true);
    // An annual plan's monthly grant expires first: its credits reset then.
    expect(planUsage(cancelled("2026-10-01T00:00:00Z"))?.ends).toBe(false);
  });

  it("reports whether a redeemed cycle resets, ends, or is unknown from has_next_cycle", () => {
    // Annual redeem with remaining cycles resets when the current month's grant expires.
    expect(
      usage({
        ...grant("annual-redeem", 1000, 250, "redeem_subscription_cycle"),
        has_next_cycle: true,
      })
    ).toMatchObject({ resetsAt: "2026-10-01T00:00:00Z", ends: false });

    // Single-month redeem or the final month of an annual redeem ends when it expires.
    expect(
      usage({
        ...grant("final-redeem", 1000, 250, "redeem_subscription_cycle"),
        has_next_cycle: false,
      })
    ).toMatchObject({ resetsAt: "2026-10-01T00:00:00Z", ends: true });

    // Without next-cycle information, leave ends=null so clients show only this batch's expiry date.
    expect(
      usage(grant("unknown-redeem", 1000, 250, "redeem_subscription_cycle"))
    ).toMatchObject({ resetsAt: "2026-10-01T00:00:00Z", ends: null });
  });

  it("prefers the expiry of cycle grants with remaining credits over an earlier exhausted cycle grant", () => {
    const oldExhausted: BillingGrant = {
      ...grant("old", 20_000_000, 0, "subscription_cycle"),
      expires_at: "2026-12-15T00:00:00Z",
    };
    const activeAnnualRedeemed: BillingGrant = {
      ...grant("new", 60_000_000, 59_636_846, "redeem_subscription_cycle"),
      expires_at: "2027-01-01T00:00:00Z",
      has_next_cycle: true,
    };
    const activeFinalRedeemed: BillingGrant = {
      ...grant("new-final", 60_000_000, 59_636_846, "redeem_subscription_cycle"),
      expires_at: "2027-01-01T00:00:00Z",
      has_next_cycle: false,
    };
    expect(usage(oldExhausted, activeAnnualRedeemed)).toMatchObject({
      resetsAt: "2027-01-01T00:00:00Z",
      ends: false,
    });
    expect(
      planUsage({
        ...summary(59_636_846),
        active_grants: [activeFinalRedeemed],
        active_subscription: {
          package_code: plan.package_code,
          package_version: plan.package_version,
          status: "active",
          source_id: "sub_redeem",
          source_metadata: {},
        },
      })
    ).toMatchObject({
      resetsAt: "2027-01-01T00:00:00Z",
      ends: true,
    });
    // Still reports resetsAt when all cycle grants are exhausted.
    expect(usage(oldExhausted)).toMatchObject({
      usedPercent: 100,
      resetsAt: "2026-12-15T00:00:00Z",
      ends: false,
    });
  });

  it("says a self-hosted workspace's credits have no limit", async () => {
    const t = setup();
    t.api.on("GET", summaryPath(), {
      billing_account_id: "billing-1",
      current_credits: 0,
      active_grants: [
        {
          id: "selfhost",
          package_code: null,
          package_version: null,
          original_credits: 0,
          remaining_credits: 0,
          valid_from: "2020-01-01T00:00:00Z",
          expires_at: "9999-12-31T23:59:59Z",
          source_type: "selfhost",
          source_id: WS,
        },
      ],
    });
    const page = t.watch<BillingValue>({ topic: "billing" });
    await t.time.pass(100);
    expect(page()).toMatchObject({ status: "ready", unlimited: true, planUsage: null });
  });
});

/** A Team Workspace member's summary: the org pays, so only the pool and the member's cap say anything. */
function team(pool: number, member: number, status = "active"): BillingSummary {
  return {
    billing_account_id: "member-1",
    current_credits: Math.min(pool, member),
    managed_by_org: true,
    active_grants: [],
    team_pool: {
      status,
      pool_total_credits: 0,
      pool_remaining_credits: pool,
      member_cap_credits: 80_000_000,
      member_remaining_credits: member,
    },
  };
}

describe("the low-credit warning", () => {
  it("warns at each lower threshold, stays closed once dismissed, and comes back for new grants", async () => {
    const t = setup();
    let current = summary(500);
    t.api.on("GET", summaryPath(), () => json(200, current));
    const topic = { topic: "creditWarning", workspace: WS };
    const warning = t.watch<CreditWarning | null>(topic);
    await t.time.pass(100);
    expect(warning()).toEqual({ percent: 50, threshold: 50 });

    await t.client.call("billing.dismissWarning", { workspace: WS });
    await t.time.pass(100);
    expect(warning()).toBeNull();
    // Still at 50%: a read a minute later shows nothing.
    await t.time.pass(60_000, 1_000);
    expect(warning()).toBeNull();

    for (const [remaining, threshold] of [
      [100, 10],
      [50, 5],
    ] as const) {
      current = summary(remaining);
      await t.client.call("billing.refresh", { workspace: WS });
      await t.time.pass(100);
      expect(warning()).toEqual({ percent: remaining / 10, threshold });
      await t.client.call("billing.dismissWarning", { workspace: WS });
      await t.time.pass(100);
      expect(warning()).toBeNull();
    }

    // The dismissal is kept on the device: a new core does not warn again for the same grants.
    t.core.close();
    const again = setup(t.host);
    again.api.on("GET", summaryPath(), () => json(200, current));
    const shown = again.watch<CreditWarning | null>(topic);
    await again.time.pass(100);
    expect(shown()).toBeNull();
    current = summary(500, "grant-2");
    await again.client.call("billing.refresh", { workspace: WS });
    await again.time.pass(100);
    expect(shown()).toEqual({ percent: 50, threshold: 50 });
  });

  it("does not warn early from rounding, guess at unknown grants, or keep a warning after a failed read", async () => {
    const t = setup();
    let current: BillingSummary | null = summary(501);
    t.api.on("GET", summaryPath(), () => (current ? json(200, current) : offline()));
    const warning = t.watch<CreditWarning | null>({
      topic: "creditWarning",
      workspace: WS,
    });
    await t.time.pass(100);
    expect(warning()).toBeNull();

    current = summary(100);
    current.active_grants[0]!.package_code = null;
    delete current.active_grants[0]!.original_credits;
    await t.client.call("billing.refresh", { workspace: WS });
    await t.time.pass(100);
    expect(warning()).toBeNull();

    current = summary(100);
    await t.client.call("billing.refresh", { workspace: WS });
    await t.time.pass(100);
    expect(warning()).toEqual({ percent: 10, threshold: 10 });

    current = null;
    await t.time.pass(60_000, 1_000);
    expect(warning()).toBeNull();
  });

  it("calls spent credits or every grant expired out of credits, even after a low warning was closed", async () => {
    const t = setup();
    let current: BillingSummary = summary(50);
    t.api.on("GET", summaryPath(), () => json(200, current));
    const warning = t.watch<CreditWarning | null>({
      topic: "creditWarning",
      workspace: WS,
    });
    await t.time.pass(100);
    expect(warning()).toEqual({ percent: 5, threshold: 5 });
    await t.client.call("billing.dismissWarning", { workspace: WS });

    current = summary(0);
    await t.client.call("billing.refresh", { workspace: WS });
    await t.time.pass(100);
    expect(warning()).toEqual({ percent: 0, threshold: 0 });

    current = { ...summary(0), active_grants: [] };
    await t.client.call("billing.refresh", { workspace: WS });
    await t.time.pass(100);
    expect(warning()).toEqual({ percent: 0, threshold: 0 });

    // A spent grant whose package is unknown stays silent: it may be unlimited.
    current = summary(0, "grant-unknown");
    current.active_grants[0]!.package_code = null;
    delete current.active_grants[0]!.original_credits;
    await t.client.call("billing.refresh", { workspace: WS });
    await t.time.pass(100);
    expect(warning()).toBeNull();
  });

  it("holds a Team Workspace's stop while its org pool or the member's cap is spent, and cannot be dismissed", async () => {
    const t = setup();
    let current = team(0, 80_000_000);
    t.api.on("GET", summaryPath("ws-2"), () => json(200, current));
    const warning = t.watch<CreditWarning | null>({
      topic: "creditWarning",
      workspace: "ws-2",
    });
    await t.time.pass(100);
    expect(warning()).toEqual({
      percent: 0,
      threshold: 0,
      scope: "team_pool_exhausted",
    });
    await t.client.call("billing.dismissWarning", { workspace: "ws-2" });
    await t.time.pass(100);
    expect(warning()).toEqual({
      percent: 0,
      threshold: 0,
      scope: "team_pool_exhausted",
    });

    current = team(1_000, 0);
    await t.client.call("billing.refresh", { workspace: "ws-2" });
    await t.time.pass(100);
    expect(warning()).toEqual({ percent: 0, threshold: 0, scope: "team_member_cap" });

    current = team(1_000, 500);
    await t.client.call("billing.refresh", { workspace: "ws-2" });
    await t.time.pass(100);
    expect(warning()).toBeNull();

    // A member no longer in the org: the pool says nothing about them.
    current = team(0, 0, "suspended");
    await t.client.call("billing.refresh", { workspace: "ws-2" });
    await t.time.pass(100);
    expect(warning()).toBeNull();
  });

  it("reads the balance once a minute while watched, the plans once, and nothing once let go", async () => {
    const t = setup();
    t.api.on("GET", summaryPath(), summary(1000));
    const topic = { topic: "creditWarning", workspace: WS };
    t.watch(topic);
    await t.time.pass(100);
    expect(t.api.seen("GET", summaryPath())).toHaveLength(1);
    await t.time.pass(60_000, 1_000);
    expect(t.api.seen("GET", summaryPath())).toHaveLength(2);
    expect(t.api.seen("GET", plansPath)).toHaveLength(1);
    // Let go, the topic is kept a minute more (a page that comes straight back), then nothing is read.
    t.unwatch(topic);
    await t.time.pass(180_000, 10_000);
    expect(t.api.seen("GET", summaryPath())).toHaveLength(3);
  });
});

describe("the usage and billing page", () => {
  it("shows the preferred workspace's plans and balance, kept on the device for the next run", async () => {
    const t = setup();
    t.api.on("GET", summaryPath("ws-2"), summary(250));
    const page = t.watch<BillingValue>({ topic: "billing", prefer: "ws-2" });
    await t.time.pass(100);
    expect(page()).toMatchObject({
      status: "ready",
      workspace: { id: "ws-2", name: "Team" },
      plans: [{ plan_key: "monthly" }],
      summary: { current_credits: 250 },
      allowance: { percent: 25, total: 1000 },
      unlimited: false,
    });
    t.core.close();

    // Offline next time: what was read shows.
    const host = t.host;
    const again = setup(host);
    host.api.on("GET", summaryPath("ws-2"), offline());
    host.api.on("GET", plansPath, offline());
    host.api.on("GET", "/v1/comma/workspaces", offline());
    const cached = again.watch<BillingValue>({ topic: "billing", prefer: "ws-2" });
    await again.time.pass(100);
    expect(cached()).toMatchObject({
      status: "ready",
      summary: { current_credits: 250 },
    });
  });

  it("says it is unavailable when nothing could be read, and reads again when asked", async () => {
    const t = setup();
    let up = false;
    t.api.on("GET", summaryPath(), () => (up ? json(200, summary(1000)) : offline()));
    const page = t.watch<BillingValue>({ topic: "billing" });
    await t.time.pass(100);
    expect(page()).toEqual({ status: "unavailable" });
    up = true;
    await t.client.call("billing.refresh", {});
    await t.time.pass(100);
    expect(page()).toMatchObject({ status: "ready", workspace: { id: WS } });
  });

  it("reads once for a page refreshed as it opens, and again for a refresh after that read", async () => {
    const t = setup();
    t.api.on("GET", summaryPath(), summary(1000));
    const reads = () =>
      ["/v1/comma/workspaces", plansPath, summaryPath()].map(
        (path) => t.api.seen("GET", path).length
      );
    // The page starts the topic, and its entry asks again while that read runs.
    const release = t.api.hold("GET", summaryPath());
    const page = t.watch<BillingValue>({ topic: "billing" });
    await t.time.pass(100);
    const entered = t.client.call("billing.refresh", {});
    await t.time.pass(100);
    release();
    await t.time.pass(100);
    await entered;
    expect(page()).toMatchObject({
      status: "ready",
      summary: { current_credits: 1000 },
    });
    expect(reads()).toEqual([1, 1, 1]);

    const again = t.client.call("billing.refresh", {});
    await t.time.pass(100);
    await again;
    expect(reads()).toEqual([2, 2, 2]);
  });

  it("sends Stripe back to the API's return page for this environment", async () => {
    const t = setup();
    t.api.on("POST", `/v1/comma/workspaces/${WS}/billing/checkout`, {
      id: "cs_1",
      provider: "stripe",
      url: "https://checkout.stripe.com/c/pay/cs_1",
    });
    t.api.on("POST", `/v1/comma/workspaces/${WS}/billing/portal`, {
      id: "bps_1",
      provider: "stripe",
      url: "https://billing.stripe.com/p/session/1",
    });
    const checkout = t.client.call("billing.checkout", {
      workspace: WS,
      plan: "monthly",
      return: back,
    });
    const portal = t.client.call("billing.portal", { workspace: WS, return: back });
    await t.time.pass(100);
    expect(await checkout).toEqual({ url: "https://checkout.stripe.com/c/pay/cs_1" });
    expect(await portal).toEqual({ url: "https://billing.stripe.com/p/session/1" });
    expect(
      t.api.seen("POST", `/v1/comma/workspaces/${WS}/billing/checkout`)[0]!.body
    ).toMatchObject({
      plan_key: "monthly",
      success_url: returnPage("success"),
      cancel_url: returnPage("cancel"),
    });
    expect(
      t.api.seen("POST", `/v1/comma/workspaces/${WS}/billing/portal`)[0]!.body
    ).toMatchObject({
      return_url: returnPage("portal"),
    });
  });

  it("reads, enables and disables personal auto top-up with the billing API's raw credit amounts", async () => {
    const t = setup();
    const path = `/v1/comma/workspaces/${WS}/billing/auto-topup`;
    const settings = {
      enabled: true,
      threshold_credits: 1_000_000,
      pack_version: "2027-01-50",
      monthly_cap_credits: 100_000_000,
    } as const;
    const saved = { ...settings, payment_method_id: "pm_test" };
    t.api.on("GET", path, { enabled: false });
    t.api.on("PUT", path, saved);

    const initial = t.client.call("billing.getAutoTopup", { workspace: WS });
    await t.time.pass(100);
    expect(await initial).toEqual({ enabled: false });

    const enable = t.client.call("billing.setAutoTopup", { workspace: WS, settings });
    await t.time.pass(100);
    expect(await enable).toEqual(saved);
    expect(t.api.seen("PUT", path)[0]?.body).toEqual(settings);

    t.api.on("PUT", path, { ...saved, enabled: false });
    const disable = t.client.call("billing.setAutoTopup", {
      workspace: WS,
      settings: { enabled: false },
    });
    await t.time.pass(100);
    expect(await disable).toMatchObject({ enabled: false, pack_version: "2027-01-50" });
    expect(t.api.seen("PUT", path)[1]?.body).toEqual({ enabled: false });
  });

  it("confirms a quoted plan change with the quote's own request id, then reads the balance again", async () => {
    const t = setup();
    t.api.on("GET", summaryPath(), summary(1000));
    const preview = {
      amount_minor: 1000,
      currency: "usd",
      effect: "upgrade",
      current_price_id: "price_current",
      proration_date: 1234,
      period_end: 5678,
    };
    t.api.on(
      "POST",
      `/v1/comma/workspaces/${WS}/billing/subscription/preview`,
      preview
    );
    t.api.on("POST", `/v1/comma/workspaces/${WS}/billing/subscription/change`, {
      id: "change-1",
      provider: "stripe",
      effect: "payment_required",
      url: "https://checkout.stripe.com/pay/upgrade",
    });
    const quoted = t.client.call("billing.previewChange", {
      workspace: WS,
      plan: "pro",
    });
    await t.time.pass(100);
    const quote = (await quoted) as { preview: unknown; request: string };
    expect(quote.preview).toEqual(preview);
    const changed = t.client.call("billing.change", {
      workspace: WS,
      plan: "pro",
      preview: quote.preview,
      request: quote.request,
      return: back,
    });
    await t.time.pass(100);
    expect(await changed).toEqual({ url: "https://checkout.stripe.com/pay/upgrade" });
    expect(
      t.api.seen("POST", `/v1/comma/workspaces/${WS}/billing/subscription/change`)[0]!
        .body
    ).toEqual({
      plan_key: "pro",
      current_price_id: "price_current",
      proration_date: 1234,
      period_end: 5678,
      success_url: returnPage("subscription"),
      client_request_id: quote.request,
    });
    expect(t.api.seen("GET", summaryPath())).toHaveLength(1);
  });

  it("refuses a redeem with the server's code, and reads the balance after one that worked", async () => {
    const t = setup();
    const redeemPath = `/v1/comma/workspaces/${WS}/billing/redeem`;
    t.api.on("GET", summaryPath(), summary(1000));
    t.api.on("POST", redeemPath, json(404, { error: "redeem_code_not_found" }));
    const refused = expect(
      t.client.call("billing.redeem", { workspace: WS, code: "NOPE" })
    ).rejects.toMatchObject({ code: "redeem_code_not_found" });
    await t.time.pass(100);
    await refused;
    t.api.on("POST", redeemPath, { grant: { remaining_credits: 500 } });
    const redeemed = t.client.call("billing.redeem", { workspace: WS, code: " GIFT " });
    await t.time.pass(100);
    await redeemed;
    expect(t.api.seen("POST", redeemPath)[1]!.body).toMatchObject({ code: "GIFT" });
    expect(t.api.seen("GET", summaryPath())).toHaveLength(1);
  });

  it("after a return from Stripe, reads the balance on a backoff until it changes", async () => {
    const t = setup();
    let current = summary(1000);
    t.api.on("GET", summaryPath(), () => json(200, current));
    const page = t.watch<BillingValue>({ topic: "billing" });
    await t.time.pass(100);
    expect(t.api.seen("GET", summaryPath())).toHaveLength(1);
    await t.client.call("billing.returned", { workspace: WS });
    // 600 ms, then 1.2 s more: the webhook has not landed.
    await t.time.pass(1_900, 100);
    expect(t.api.seen("GET", summaryPath())).toHaveLength(3);
    current = summary(2000, "grant-2");
    await t.time.pass(2_500, 100);
    expect(t.api.seen("GET", summaryPath())).toHaveLength(4);
    expect(page()).toMatchObject({ summary: { current_credits: 2000 } });
    // It changed: no more reads.
    await t.time.pass(40_000, 1_000);
    expect(t.api.seen("GET", summaryPath())).toHaveLength(4);
  });
});

describe("buying through the app's store", () => {
  const intentPath = `/v1/comma/workspaces/${WS}/billing/store/intent`;
  const storePlan = { ...plan, apple_product_id: "monthly" };

  function storeSetup() {
    const host = new FakeHost();
    const store = new FakeStore();
    store.prices.set("monthly", "$12.99");
    host.store = store;
    const t = setup(host);
    t.api.on("GET", plansPath, { data: [storePlan] });
    t.api.on("GET", summaryPath(), summary(1000));
    t.api.on("POST", intentPath, {
      provider: "apple",
      product_id: "monthly",
      account_token: "token-1",
    });
    t.api.on("POST", recordPath(), { recorded: true });
    return { ...t, store };
  }

  it("shows the store's price, and finishes a purchase once the server recorded it", async () => {
    const t = storeSetup();
    const page = t.watch<BillingValue>({ topic: "billing" });
    await t.time.pass(100);
    expect(page()).toMatchObject({
      status: "ready",
      store: { provider: "apple", prices: { monthly: "$12.99" } },
    });

    const bought = t.client.call("billing.storePurchase", {
      workspace: WS,
      plan: "monthly",
    });
    await t.time.pass(100);
    expect(await bought).toEqual({ status: "recorded" });
    expect(t.api.seen("POST", intentPath)[0]!.body).toEqual({
      provider: "apple",
      plan_key: "monthly",
    });
    expect(t.store.purchases).toEqual([
      { productId: "monthly", accountToken: "token-1" },
    ]);
    expect(t.api.seen("POST", recordPath())[0]!.body).toEqual({
      provider: "apple",
      transaction_id: "1001",
    });
    expect(t.store.finished).toEqual(["1001"]);
    // The balance is read again for the credits.
    expect(t.api.seen("GET", summaryPath())).toHaveLength(2);
  });

  it("prices only the plans the store sells: a Stripe-only plan has no store price, so the phone offers no purchase of it", async () => {
    const t = storeSetup();
    const webOnly = {
      ...plan,
      plan_key: "comma_personal_monthly_v1",
      package_code: "comma_personal",
      apple_product_id: null,
    };
    t.api.on("GET", plansPath, { data: [storePlan, webOnly] });
    const page = t.watch<BillingValue>({ topic: "billing" });
    await t.time.pass(100);
    expect(page()).toMatchObject({
      status: "ready",
      store: { provider: "apple", prices: { monthly: "$12.99" } },
    });
    const prices = (page() as { store: { prices: Record<string, string> } }).store
      .prices;
    expect(Object.keys(prices)).toEqual(["monthly"]);
  });

  it("reports nothing for a purchase given up or waiting for approval", async () => {
    const t = storeSetup();
    for (const status of ["cancelled", "pending"] as const) {
      t.store.next = status;
      const bought = t.client.call("billing.storePurchase", {
        workspace: WS,
        plan: "monthly",
      });
      await t.time.pass(100);
      expect(await bought).toEqual({ status });
    }
    expect(t.api.seen("POST", recordPath())).toHaveLength(0);
    expect(t.store.finished).toEqual([]);
  });

  it("buys nothing when the server refuses: another channel's subscription runs", async () => {
    const t = storeSetup();
    t.api.on("POST", intentPath, json(409, { error: "subscription_active_elsewhere" }));
    const refused = expect(
      t.client.call("billing.storePurchase", { workspace: WS, plan: "monthly" })
    ).rejects.toMatchObject({ code: "subscription_active_elsewhere" });
    await t.time.pass(100);
    await refused;
    expect(t.store.purchases).toEqual([]);
  });

  it("keeps a paid transaction the server could not record, and records it when the app settles", async () => {
    const t = storeSetup();
    t.api.on("POST", recordPath(), json(502, { error: "store_unavailable" }));
    const bought = t.client.call("billing.storePurchase", {
      workspace: WS,
      plan: "monthly",
    });
    await t.time.pass(100);
    expect(await bought).toEqual({ status: "pending" });
    expect(t.store.open.map((transaction) => transaction.id)).toEqual(["1001"]);

    // At the next launch, with a renewal the store handed over meanwhile: both go through the first workspace.
    t.store.deliver("monthly");
    t.api.on("POST", recordPath(), { recorded: true });
    const settled = t.client.call("billing.storeSettle", {});
    await t.time.pass(100);
    expect(await settled).toEqual({ recorded: 2 });
    expect(t.store.finished).toEqual(["1001", "1002"]);
    expect(t.store.open).toEqual([]);
  });

  it("finishes a transaction the server will never record, and reads nothing for it", async () => {
    const t = storeSetup();
    t.store.deliver("monthly");
    t.api.on(
      "POST",
      recordPath(),
      json(422, { error: "store_transaction_not_recordable" })
    );
    const settled = t.client.call("billing.storeSettle", { workspace: WS });
    await t.time.pass(100);
    expect(await settled).toEqual({ recorded: 0 });
    expect(t.store.finished).toEqual(["1001"]);
    expect(t.api.seen("GET", summaryPath())).toHaveLength(0);
  });

  it("finishes an unrecordable purchase and answers unrecordable", async () => {
    const t = storeSetup();
    t.api.on(
      "POST",
      recordPath(),
      json(422, { error: "store_transaction_not_recordable" })
    );
    const bought = t.client.call("billing.storePurchase", {
      workspace: WS,
      plan: "monthly",
    });
    await t.time.pass(100);
    expect(await bought).toEqual({ status: "unrecordable" });
    expect(t.store.finished).toEqual(["1001"]);
    expect(t.api.seen("GET", summaryPath())).toHaveLength(0);
  });

  it("re-scans when a transaction arrives while a settle is already running", async () => {
    const t = storeSetup();
    t.store.deliver("monthly");
    const release = t.api.hold("POST", recordPath());
    const first = t.client.call("billing.storeSettle", { workspace: WS });
    await t.time.pass(100);

    // While the first settle is reporting 1001, another transaction arrives and restore asks to settle.
    t.store.deliver("monthly");
    const second = t.client.call("billing.storeRestore", { workspace: WS });
    await t.time.pass(100);

    release();
    await t.time.pass(100);
    expect(await first).toEqual({ recorded: 2 });
    expect(await second).toEqual({ recorded: 2 });
    expect(t.store.finished).toEqual(["1001", "1002"]);
    expect(t.store.open).toEqual([]);
  });

  it("retries reading store prices on refresh when the first read returned empty", async () => {
    const t = storeSetup();
    t.store.prices.clear();
    const page = t.watch<BillingValue>({ topic: "billing" });
    await t.time.pass(100);
    expect(page()).toMatchObject({
      status: "ready",
      store: { provider: "apple", prices: {} },
    });

    t.store.prices.set("monthly", "$12.99");
    await t.client.call("billing.refresh", {});
    await t.time.pass(100);
    expect(page()).toMatchObject({
      status: "ready",
      store: { provider: "apple", prices: { monthly: "$12.99" } },
    });
  });

  it("restores purchases: asks the store again, then settles what it handed back", async () => {
    const t = storeSetup();
    t.store.deliver("monthly");
    const restored = t.client.call("billing.storeRestore", { workspace: WS });
    await t.time.pass(100);
    expect(await restored).toEqual({ recorded: 1 });
    expect(t.store.syncs).toBe(1);
    await t.client.call("billing.storeManage", {});
    expect(t.store.manages).toBe(1);
  });

  it("refuses a store purchase where the app sells through no store", async () => {
    const t = setup();
    const page = t.watch<BillingValue>({ topic: "billing" });
    t.api.on("GET", summaryPath(), summary(1000));
    await t.time.pass(100);
    expect(page()).toMatchObject({ status: "ready", store: null });
    await expect(
      t.client.call("billing.storePurchase", { workspace: WS, plan: "monthly" })
    ).rejects.toMatchObject({ code: "unsupported" });
    expect(t.api.seen("POST", intentPath)).toHaveLength(0);
  });
});
