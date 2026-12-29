import { flush } from "@comma/test-utils/fake-clock";
import { settle as waitForResponse } from "@comma/test-utils/settle";
import { testEpoch } from "@comma/test-utils/test-clock";
import { act, cleanup, render, screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { afterEach, describe, expect, it, vi } from "vitest";
import { createBftApi } from "./api";
import { App } from "./App";
import type {
  BillingAudit,
  BillingAutoTopupUpdate,
  BillingControls,
  BillingControlsUpdate,
  BillingOverview,
} from "./billingApi";
import { ApiContext } from "./resource";
import { memberBreakdown } from "./SettingsBillingAudit";
import { SettingsBillingPage } from "./SettingsBillingPage";

const postedAt = (hoursAgo: number) =>
  new Date(testEpoch - hoursAgo * 3_600_000).toISOString();

const billingDemoPeople = [
  { id: "12d38d65-4371-4af3-9d53-c53890e63801", name: "Lin", email: "lin@example.com" },
  {
    id: "12d38d65-4371-4af3-9d53-c53890e63802",
    name: "Alex",
    email: "alex@example.com",
  },
];
const billingDemoSwarms = [
  { id: "12d38d65-4371-4af3-9d53-c53890e63811", name: "Support Desk" },
  { id: "12d38d65-4371-4af3-9d53-c53890e63812", name: "Engineering" },
];

function billingDemoOverview(): BillingOverview {
  const overview: BillingOverview = {
    remaining_credits: 642_500_000,
    expiring_credits: 142_500_000,
    prepaid_credits: 500_000_000,
    topup_available: true,
    payment_method: { has_payment_method: true, brand: "visa", last4: "4242" },
    auto_topup: {
      enabled: false,
      threshold_credits: 50_000_000,
      amount_credits: 100_000_000,
      monthly_cap_credits: 500_000_000,
      paused_reason: "card_declined",
      paused_at: postedAt(2),
    },
    recent_auto_topups: [
      {
        id: "topup_failed",
        inserted_at: postedAt(2),
        updated_at: postedAt(2),
        amount_credits: 100_000_000,
        amount_cents: 10_000,
        currency: "usd",
        status: "failed",
        failure_code: "card_declined",
        triggered_balance_credits: 45_000_000,
      },
      {
        id: "topup_paid",
        inserted_at: postedAt(86),
        updated_at: postedAt(86),
        amount_credits: 100_000_000,
        amount_cents: 10_000,
        currency: "usd",
        status: "succeeded",
        failure_code: null,
        triggered_balance_credits: 38_000_000,
      },
    ],
  };
  const state =
    typeof window === "undefined"
      ? null
      : new URLSearchParams(window.location.search).get("billing-state");
  if (state !== "no-card" && state !== "low-balance") return overview;
  return {
    ...overview,
    remaining_credits: 0,
    expiring_credits: 0,
    prepaid_credits: 0,
    payment_method:
      state === "no-card"
        ? { has_payment_method: false, brand: null, last4: null }
        : overview.payment_method,
    auto_topup: { ...overview.auto_topup, paused_reason: null, paused_at: null },
    recent_auto_topups: [],
  };
}

function billingDemoControls(): BillingControls {
  const [swarm] = billingDemoSwarms;
  return {
    daily_spend_cap_credits: 150_000_000,
    monthly_spend_cap_credits: 2_000_000_000,
    daily_used_credits: 72_800_000,
    monthly_used_credits: 910_200_000,
    alert_thresholds_pct: [50, 80, 100],
    alert_channels: { email: true, slack: true, feishu: false, lark: false },
    alert_targets: {
      extra_emails: ["billing@example.com"],
      slack_project_id: swarm!.id,
      slack_connect_id: "billing_slack",
      slack_channel_id: "C000BILLING",
    },
    recent_alerts: [
      {
        id: "alert_2",
        alert_kind: "auto_topup_failed",
        period_key: postedAt(2).slice(0, 10),
        threshold_pct: 0,
        channel: "email",
        status: "sent",
        error: null,
        inserted_at: postedAt(2),
      },
      {
        id: "alert_1",
        alert_kind: "daily_threshold",
        period_key: postedAt(25).slice(0, 10),
        threshold_pct: 80,
        channel: "slack",
        status: "sent",
        error: null,
        inserted_at: postedAt(25),
      },
    ],
  };
}

const overviewByOrg = new Map<string, BillingOverview>();
const controlsByOrg = new Map<string, BillingControls>();
const generalByOrg = new Map<string, unknown>();
const mockJson = (data: unknown, status = 200) => Response.json(data, { status });
const ok = (data: unknown) => mockJson({ ok: true, data });

function demoAuditRows(params: URLSearchParams): BillingAudit["items"] {
  const rows = Array.from({ length: 12 }, (_, index) => {
    const person = billingDemoPeople[index % billingDemoPeople.length]!;
    const swarm =
      index % 3 === 0 ? null : billingDemoSwarms[index % billingDemoSwarms.length]!;
    const charged = (12 - index) * 750_000;
    const member = swarm && index % 4 === 1 ? null : person;
    return {
      id: `usage_${index}`,
      inserted_at: postedAt(index + 1),
      source: swarm ? "swarm" : "team_workspace",
      source_key: `charge_${index}`,
      member_user_id: member?.id ?? null,
      member_name: member?.name ?? null,
      member_email: member?.email ?? null,
      project_id: swarm?.id ?? null,
      swarm_name: swarm?.name ?? null,
      resource_kind: "llm",
      provider: index % 2 ? "anthropic" : "openai",
      model: index % 2 ? "claude-sonnet" : "gpt-5",
      calculated_credits: charged,
      charged_credits: charged,
      grace_credits: 0,
      credits_per_usd: 1_000_000,
      usd_amount: String(charged / 1_000_000),
      status: "charged",
    };
  });
  const from = params.get("from");
  const to = params.get("to");
  return rows.filter((row) => {
    const match = [
      "source",
      "member_user_id",
      "project_id",
      "provider",
      "model",
      "resource_kind",
    ] as const;
    return (
      (!from || row.inserted_at >= from) &&
      (!to || row.inserted_at < to) &&
      match.every(
        (key) =>
          !params.get(key) || params.get(key) === "all" || params.get(key) === row[key]
      )
    );
  });
}

const auditTotals = (selected: BillingAudit["items"]) => {
  const credits = selected.reduce((sum, row) => sum + row.charged_credits, 0);
  return {
    row_count: selected.length,
    calculated_credits: credits,
    charged_credits: credits,
    grace_credits: 0,
    usd_amount: String(credits / 1_000_000),
  };
};

function billingDemoAudit(params: URLSearchParams): BillingAudit {
  const rows = demoAuditRows(params);
  const limit = Number(params.get("limit") ?? 6);
  const cursor = Number(params.get("cursor") ?? 0);
  const end = cursor + limit;
  const breakdown = <T extends keyof (typeof rows)[number]>(key: T) =>
    Array.from(new Set(rows.map((row) => row[key]))).flatMap((value) => {
      const group = rows.filter((row) => row[key] === value);
      const [first] = group;
      return first ? [{ ...first, ...auditTotals(group) }] : [];
    });
  const source = params.get("source");
  const asked = params.has("from") || params.has("to");
  const from = params.get("from") ?? (asked ? postedAt(30 * 24) : postedAt(16 * 24));
  const to = params.get("to") ?? (asked ? postedAt(0) : postedAt(-14 * 24));
  return {
    items: rows.slice(cursor, end),
    next_cursor: end < rows.length ? String(end) : null,
    has_more: end < rows.length,
    summary: {
      total: auditTotals(rows),
      by_member: breakdown("member_user_id"),
      by_swarm: breakdown("project_id").filter((row) => row.project_id !== null),
      by_model: breakdown("model"),
      has_more: { by_member: false, by_swarm: false, by_model: false },
    },
    filters: {
      from,
      to,
      source: source === "team_workspace" || source === "swarm" ? source : "all",
      member_user_id: params.get("member_user_id"),
      project_id: params.get("project_id"),
      provider: params.get("provider"),
      model: params.get("model"),
      resource_kind: params.get("resource_kind"),
      limit,
    },
    period_kind: asked ? "custom" : "billing_period",
    period_start: from,
    period_end: to,
  };
}

function billingMockReply(
  org: string,
  endpoint: string,
  method: string,
  params: URLSearchParams,
  body: unknown
) {
  const overview = overviewByOrg.get(org) ?? billingDemoOverview();
  const controls = controlsByOrg.get(org) ?? billingDemoControls();
  if (endpoint === "/overview" && method === "GET") return ok(overview);
  if (endpoint === "/controls" && method === "GET") return mockJson(controls);
  if (endpoint === "/controls" && method === "PATCH") {
    const update = body as BillingControlsUpdate;
    const { alert_channels, alert_targets, ...fields } = update;
    const updated: BillingControls = {
      ...controls,
      ...fields,
      alert_channels: { ...controls.alert_channels, ...alert_channels },
      alert_targets: Object.fromEntries(
        Object.entries({ ...controls.alert_targets, ...alert_targets }).filter(
          ([, value]) => value !== null
        )
      ),
    };
    controlsByOrg.set(org, updated);
    return mockJson(updated);
  }
  if (endpoint === "/auto-topup" && method === "PATCH") {
    const update = body as BillingAutoTopupUpdate;
    if (update.enabled && !overview.payment_method.has_payment_method)
      return mockJson(
        {
          ok: false,
          error: {
            code: "payment_method_required",
            message: "Check the billing settings and try again.",
          },
        },
        422
      );
    overview.auto_topup = {
      ...overview.auto_topup,
      ...update,
      ...(update.enabled ? { paused_reason: null, paused_at: null } : {}),
    };
    const { amount_credits: amount, threshold_credits: threshold } =
      overview.auto_topup;
    const charge =
      update.enabled && amount !== null && threshold !== null
        ? overview.remaining_credits < threshold
        : false;
    const triggered = charge
      ? {
          id: `topup_${overview.recent_auto_topups.length + 1}`,
          inserted_at: postedAt(0),
          updated_at: postedAt(0),
          amount_credits: amount!,
          amount_cents: amount! / 10_000,
          currency: "usd",
          status: "succeeded",
          failure_code: null,
          triggered_balance_credits: overview.remaining_credits,
        }
      : null;
    if (triggered) {
      overview.remaining_credits += triggered.amount_credits;
      overview.prepaid_credits += triggered.amount_credits;
      overview.recent_auto_topups = [triggered, ...overview.recent_auto_topups];
    }
    overviewByOrg.set(org, overview);
    return ok({ ...overview.auto_topup, triggered_topup: triggered });
  }
  if (endpoint === "/topup-checkout" && method === "POST") {
    return ok({
      id: "checkout_demo",
      url: `/orgs/${encodeURIComponent(org)}/settings/billing?topup=success`,
    });
  }
  if (endpoint === "/setup-checkout" && method === "POST") {
    return ok({
      id: "setup_demo",
      url: `/orgs/${encodeURIComponent(org)}/settings/billing?card=success`,
    });
  }
  if (endpoint === "/usage-audit" && method === "GET")
    return mockJson(billingDemoAudit(params));
  if (endpoint === "/usage-audit/export" && method === "GET") {
    const items = demoAuditRows(params);
    const csv = params.get("format") !== "json";
    const columns = Object.keys(items[0] ?? {});
    const contents = csv
      ? [
          columns.join(","),
          ...items.map((item) =>
            Object.values(item)
              .map((value) => JSON.stringify(value ?? ""))
              .join(",")
          ),
        ].join("\r\n")
      : JSON.stringify(items);
    return new Response(contents, {
      headers: {
        "Content-Type": csv ? "text/csv" : "application/json",
        "Content-Disposition": `attachment; filename="billing-usage.${csv ? "csv" : "json"}"`,
      },
    });
  }
  return mockJson({ error: "not_found" }, 404);
}

afterEach(() => {
  cleanup();
  window.history.replaceState(null, "", "/");
});

const checkoutUrl = "https://checkout.stripe.com/example";
const portalUrl = "https://billing.stripe.com/example";

async function mountBilling(
  org: string,
  paymentMethod?: BillingOverview["payment_method"],
  history?: BillingOverview["recent_auto_topups"]
) {
  const redirect = vi.fn();
  const reply = (input: RequestInfo | URL, init?: RequestInit) => {
    const url = new URL(String(input), "https://teams.example.com");
    const body = typeof init?.body === "string" ? JSON.parse(init.body) : {};
    const endpoint = url.pathname.split("/billing")[1] ?? "";
    const method = init?.method ?? "GET";

    if (url.pathname.endsWith("/billing/portal"))
      return Response.json({ ok: true, data: { url: portalUrl } });
    if (endpoint.endsWith("-checkout"))
      return Response.json({ ok: true, data: { id: "session_1", url: checkoutUrl } });
    if (endpoint === "/overview" && (paymentMethod || history)) {
      const demo = billingDemoOverview();
      if (paymentMethod) {
        demo.payment_method = paymentMethod;
        demo.auto_topup = { ...demo.auto_topup, paused_reason: null, paused_at: null };
      }
      if (history) demo.recent_auto_topups = history;
      return Response.json({ ok: true, data: demo });
    }
    if (url.pathname.includes("/meetings/")) {
      return Response.json({
        ok: true,
        data: {
          settings: {},
          events: [],
          connects: ["feishu", "lark"].map((provider) => ({
            connect_id: `billing_${provider}`,
            provider,
            app_name: "Billing alerts",
            state: "connected",
          })),
        },
      });
    }
    if (url.pathname.endsWith("/daily-brief/channels")) {
      return Response.json({
        ok: true,
        data: { channels: [{ id: "oc_finance", name: "Finance" }], complete: true },
      });
    }
    if (url.pathname.endsWith("/settings/general") && generalByOrg.has(org))
      return ok(generalByOrg.get(org));
    if (!endpoint)
      return Response.json({ ok: true, data: { connects: [], members: [] } });
    return billingMockReply(org, endpoint, method, url.searchParams, body);
  };
  const responseBodies: Promise<unknown>[] = [];
  const fetch = vi.fn<typeof globalThis.fetch>(async (input, init) => {
    const response = reply(input, init);
    const body = response.json();
    responseBodies.push(body);
    response.json = () => body;
    return response;
  });
  const settle = async () => {
    await flush();
    await act(async () => {
      await waitForResponse(Promise.all(responseBodies.splice(0)));
      await vi.runOnlyPendingTimersAsync();
    });
    await flush();
  };
  const api = createBftApi({ fetch, csrfToken: () => "test-csrf" });
  render(
    <ApiContext value={api}>
      <SettingsBillingPage org={org} swarms={billingDemoSwarms} redirect={redirect} />
    </ApiContext>
  );
  const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
  const openPayment = async () => {
    await user.click(
      screen.getByRole("button", { name: /Seats, auto top-up and invoices/ })
    );
    await settle();
  };
  const openCaps = () =>
    user.click(screen.getByRole("button", { name: /Spend caps and alerts/ }));
  const openAudit = () =>
    user.click(screen.getByRole("button", { name: "Usage audit" }));
  const request = (path: string, method: string) =>
    fetch.mock.calls.find(
      ([input, init]) => String(input).includes(path) && init?.method === method
    )?.[1];
  await settle();
  return {
    fetch,
    redirect,
    request,
    settle,
    user,
    openPayment,
    openCaps,
    openAudit,
  };
}

/** One member line of the audit summary. */
const memberRow = (id: string | null, dollars: number) => ({
  member_user_id: id,
  member_name: id && `Member ${id}`,
  member_email: id && `${id}@example.com`,
  calculated_credits: dollars * 1_000_000,
  charged_credits: dollars * 1_000_000,
  grace_credits: 0,
  usd_amount: String(dollars),
  row_count: 1,
});

describe("CFT Billing & audit", () => {
  it("leads with the balance and validates the custom top-up before going to Stripe", async () => {
    const { request, redirect, settle, user } = await mountBilling("topup", {
      has_payment_method: false,
      brand: null,
      last4: null,
    });
    const balance = screen.getByRole("region", { name: "Available balance" });
    expect(balance).toHaveTextContent("642,500 credits");
    expect(within(balance).getByText("142,500 credits expiring")).toBeVisible();

    await user.click(screen.getByRole("button", { name: "Add credits" }));
    const dialog = within(screen.getByRole("dialog", { name: "Add credits" }));
    const amount = dialog.getByRole("textbox", { name: "Amount (credits)" });
    const checkout = dialog.getByRole("button", { name: "Pay with Stripe" });
    expect(checkout).toBeEnabled();
    await user.clear(amount);
    await user.type(amount, "4990");
    expect(checkout).toBeDisabled();
    await user.clear(amount);
    await user.type(amount, "50000010");
    expect(checkout).toBeDisabled();
    await user.clear(amount);
    await user.type(amount, "27001");
    expect(checkout).toBeDisabled();
    await user.click(dialog.getByRole("button", { name: "25,000 credits" }));
    expect(amount).toHaveValue("25000");
    await user.clear(amount);
    await user.type(amount, "27150");
    await user.click(
      dialog.getByRole("checkbox", { name: "Save the card for auto top-up" })
    );
    await user.click(checkout);

    await settle();
    expect(redirect).toHaveBeenCalledWith(checkoutUrl);
    const posted = request("/topup-checkout", "POST");
    expect(JSON.parse(String(posted?.body))).toEqual({
      amount_cents: 2715,
      save_card: true,
    });
    expect(new Headers(posted?.headers).get("x-csrf-token")).toBe("test-csrf");
  });

  it("does not offer to replace the saved card from a top-up", async () => {
    const { request, settle, user } = await mountBilling("topup-card");
    await user.click(screen.getByRole("button", { name: "Add credits" }));
    const dialog = within(screen.getByRole("dialog", { name: "Add credits" }));
    expect(dialog.queryByRole("checkbox")).toBeNull();
    await user.click(dialog.getByRole("button", { name: "Pay with Stripe" }));
    await settle();
    expect(JSON.parse(String(request("/topup-checkout", "POST")?.body))).toEqual({
      amount_cents: 10_000,
      save_card: false,
    });
  });

  it("asks for a card when an admin turns on automatic top-ups without one", async () => {
    const { request, redirect, settle, user, openPayment } = await mountBilling(
      "no-card",
      {
        has_payment_method: false,
        brand: null,
        last4: null,
      }
    );
    await openPayment();
    await user.click(screen.getByRole("button", { name: "Turn on" }));
    const dialog = within(screen.getByRole("dialog", { name: "Add a card first" }));
    await user.click(dialog.getByRole("button", { name: "Continue to Stripe" }));
    await settle();
    expect(redirect).toHaveBeenCalledWith(checkoutUrl);
    expect(request("/setup-checkout", "POST")?.body).toBe("{}");
    expect(request("/auto-topup", "PATCH")).toBeUndefined();
  });

  it("turns on below the threshold in one step, charges the card, and shows the result", async () => {
    window.history.replaceState(null, "", "/?billing-state=low-balance");
    const { request, settle, user, openPayment } = await mountBilling("low-balance");
    await openPayment();
    await user.click(screen.getByRole("button", { name: "Turn on" }));
    const dialog = within(screen.getByRole("dialog", { name: "Turn on auto top-up" }));
    await user.click(
      dialog.getByRole("button", { name: "Turn on and charge $100 now" })
    );
    await settle();
    expect(JSON.parse(String(request("/auto-topup", "PATCH")?.body))).toEqual({
      enabled: true,
      threshold_credits: 50_000_000,
      amount_credits: 100_000_000,
      monthly_cap_credits: 500_000_000,
    });
    expect(screen.getByText("Charged $100 to the card.")).toBeVisible();
    expect(
      screen.getByText(
        "When the balance falls below 50,000 credits, add 100,000 credits, up to 500,000 credits a month."
      )
    ).toBeVisible();
    const history = within(screen.getByRole("table", { name: "Recent top-ups" }));
    expect(history.getByText("100,000 credits")).toBeVisible();
    await user.keyboard("{Escape}");
    const balance = screen.getByRole("region", { name: "Available balance" });
    expect(balance).toHaveTextContent("100,000 credits");
  });

  it("does not promise a charge when this month's top-ups already reach the limit", async () => {
    window.history.replaceState(null, "", "/?billing-state=low-balance");
    // Every test starts at testEpoch: a top-up then is this month's.
    const charged = new Date(testEpoch).toISOString();
    const { user, openPayment } = await mountBilling("capped", undefined, [
      {
        id: "topup_month",
        inserted_at: charged,
        updated_at: charged,
        amount_credits: 500_000_000,
        amount_cents: 50_000,
        currency: "usd",
        status: "succeeded",
        failure_code: null,
        triggered_balance_credits: 0,
      },
    ]);
    await openPayment();
    await user.click(screen.getByRole("button", { name: "Turn on" }));
    const dialog = within(screen.getByRole("dialog", { name: "Turn on auto top-up" }));
    expect(dialog.getByRole("button", { name: "Turn on" })).toBeEnabled();
    expect(dialog.queryByRole("button", { name: /charge/ })).toBeNull();
  });

  it("shows a saved card when Stripe does not provide its brand or last four digits", async () => {
    const { openPayment } = await mountBilling("card-on-file", {
      has_payment_method: true,
      brand: null,
      last4: null,
    });
    await openPayment();
    expect(screen.getByText("Saved card")).toBeVisible();
    expect(
      screen.getByRole("button", { name: "Manage card and invoices" })
    ).toBeEnabled();
  });

  it("explains a paused top-up, changes the card, turns it back on, and off", async () => {
    const { fetch, redirect, settle, user, openPayment } = await mountBilling("resume");
    await openPayment();
    expect(screen.getByText("Paused. Card declined.")).toBeVisible();
    const history = within(screen.getByRole("table", { name: "Recent top-ups" }));
    expect(history.getByText("Card declined")).toBeVisible();
    expect(screen.getByText("Visa •••• 4242")).toBeVisible();
    await user.click(screen.getByRole("button", { name: "Manage card and invoices" }));
    await settle();
    expect(redirect).toHaveBeenCalledWith(portalUrl);

    const patches = () =>
      fetch.mock.calls
        .filter(
          ([input, init]) =>
            String(input).includes("/auto-topup") && init?.method === "PATCH"
        )
        .map(([, init]) => JSON.parse(String(init?.body)));
    const rule = {
      threshold_credits: 50_000_000,
      amount_credits: 100_000_000,
      monthly_cap_credits: 500_000_000,
    };
    // The balance is above the threshold, so turning on charges nothing.
    await user.click(screen.getByRole("button", { name: "Turn on" }));
    await user.click(
      within(screen.getByRole("dialog", { name: "Turn on auto top-up" })).getByRole(
        "button",
        { name: "Turn on" }
      )
    );
    await settle();
    expect(patches()).toEqual([{ enabled: true, ...rule }]);
    expect(screen.queryByText("Paused. Card declined.")).toBeNull();
    expect(
      screen.getByText(
        "When the balance falls below 50,000 credits, add 100,000 credits, up to 500,000 credits a month."
      )
    ).toBeVisible();

    // Turning off keeps the saved amounts, not an edit that was never saved.
    await user.click(screen.getByRole("button", { name: "Edit" }));
    const edit = within(screen.getByRole("dialog", { name: "Edit auto top-up" }));
    const amount = edit.getByRole("textbox", { name: "Top-up amount (credits)" });
    await user.clear(amount);
    await user.type(amount, "250000");
    await user.click(edit.getByRole("button", { name: "Turn off" }));
    await settle();
    expect(patches()).toEqual([
      { enabled: true, ...rule },
      { enabled: false, ...rule },
    ]);
    expect(screen.getByRole("button", { name: "Turn on" })).toBeVisible();
  });

  it("clears a spend cap and saves alert targets for email, Slack, Feishu, and Lark", async () => {
    const { request, settle, user, openCaps } = await mountBilling("controls");
    await openCaps();
    const cap = screen.getByRole("textbox", { name: "Daily cap (credits)" });
    expect(cap).toHaveValue("150000");
    await user.clear(cap);
    const addresses = screen.getByRole("textbox", { name: "Also send to" });
    await user.clear(addresses);
    await user.type(addresses, "lin@example.com");
    await user.click(screen.getByRole("switch", { name: "Slack" }));
    await user.click(screen.getByRole("switch", { name: "Feishu" }));
    await user.click(screen.getByRole("switch", { name: "Lark" }));

    for (const channel of ["Feishu", "Lark"]) {
      const group = within(screen.getByRole("group", { name: channel }));
      for (const [label, option] of [
        ["Agent Swarm", "Support Desk"],
        ["Bot", "Billing alerts"],
        ["Channel or group", /Finance/],
      ] as const) {
        const trigger = group.getByRole("button", { name: label });
        await settle();
        expect(trigger).toBeEnabled();
        await user.click(trigger);
        const picker = within(screen.getByRole("dialog", { name: label }));
        await user.click(picker.getByRole("button", { name: option }));
      }
    }
    await user.click(screen.getByRole("button", { name: "Save" }));
    await settle();
    expect(JSON.parse(String(request("/controls", "PATCH")?.body))).toEqual({
      daily_spend_cap_credits: null,
      alert_channels: { slack: false, feishu: true, lark: true },
      alert_targets: {
        extra_emails: ["lin@example.com"],
        feishu_project_id: billingDemoSwarms[0]?.id,
        feishu_connect_id: "billing_feishu",
        feishu_chat_id: "oc_finance",
        lark_project_id: billingDemoSwarms[0]?.id,
        lark_connect_id: "billing_lark",
        lark_chat_id: "oc_finance",
      },
    });
    expect(screen.getByRole("textbox", { name: "Daily cap (credits)" })).toHaveValue(
      ""
    );
    expect(screen.getByText("Saved")).toBeVisible();
  });

  it("shows a bad cap on its field and leaves alert percentages alone without caps", async () => {
    const { request, settle, user, openCaps } = await mountBilling("caps");
    await openCaps();
    const daily = screen.getByRole("textbox", { name: "Daily cap (credits)" });
    await user.clear(daily);
    await user.type(daily, "0");
    await user.click(screen.getByRole("button", { name: "Save" }));
    expect(
      screen.getByText("Enter more than 0 credits, or leave blank for no cap.")
    ).toBeVisible();
    expect(request("/controls", "PATCH")).toBeUndefined();

    // Percentages of no cap do nothing: a bad value no longer blocks the save.
    const thresholds = screen.getByRole("textbox", { name: "Alert at (% of cap)" });
    await user.clear(thresholds);
    await user.type(thresholds, "abc");
    await user.clear(daily);
    await user.clear(screen.getByRole("textbox", { name: "Monthly cap (credits)" }));
    expect(screen.queryByRole("textbox", { name: "Alert at (% of cap)" })).toBeNull();
    await user.click(screen.getByRole("button", { name: "Save" }));
    await settle();
    expect(JSON.parse(String(request("/controls", "PATCH")?.body))).toEqual({
      daily_spend_cap_credits: null,
      monthly_spend_cap_credits: null,
    });
  });

  it("pages the audit, applies its source filter at once, and downloads with the applied filters", async () => {
    const { fetch, settle, user, openAudit } = await mountBilling("audit");
    await openAudit();
    expect(screen.getAllByText("lin@example.com")).not.toHaveLength(0);
    const audit = within(screen.getByRole("table", { name: "Usage audit" }));
    expect(audit.getAllByRole("row")).toHaveLength(7);
    await user.click(screen.getByRole("button", { name: "Next page" }));
    await settle();
    expect(screen.getByText("2", { selector: "output" })).toBeVisible();
    expect(audit.getAllByRole("row")).toHaveLength(7);
    await user.click(screen.getByRole("button", { name: "Previous page" }));
    expect(screen.getByText("1", { selector: "output" })).toBeVisible();
    await user.click(screen.getByRole("button", { name: "Source" }));
    await user.click(
      within(screen.getByRole("dialog", { name: "Source" })).getByRole("button", {
        name: "Team Workspace",
      })
    );
    await settle();
    expect(screen.getByRole("link", { name: "Export CSV" })).toHaveAttribute(
      "download"
    );
    for (const [label, format] of [
      ["Export CSV", "csv"],
      ["Export JSON", "json"],
    ] as const) {
      const href = screen.getByRole("link", { name: label }).getAttribute("href");
      const url = new URL(href ?? "", "https://teams.example.com");
      expect(url.pathname).toBe(
        "/dashboard/api/v1/orgs/audit/billing/usage-audit/export"
      );
      expect(url.searchParams.get("source")).toBe("team_workspace");
      expect(url.searchParams.get("format")).toBe(format);
      expect(url.searchParams.has("from")).toBe(true);
      expect(url.searchParams.has("cursor")).toBe(false);
    }
    expect(fetch.mock.calls.some(([input]) => String(input).includes("cursor=6"))).toBe(
      true
    );

    // One Agent Swarm narrows the source too.
    await user.click(screen.getByRole("button", { name: "Source" }));
    await user.click(
      within(screen.getByRole("dialog", { name: "Source" })).getByRole("button", {
        name: /Support Desk/,
      })
    );
    await settle();
    const last = new URL(
      String(fetch.mock.calls.at(-1)?.[0]),
      "https://teams.example.com"
    );
    expect(last.pathname).toBe("/dashboard/api/v1/orgs/audit/billing/usage-audit");
    expect(last.searchParams.get("source")).toBe("swarm");
    expect(last.searchParams.get("project_id")).toBe(billingDemoSwarms[0]?.id);
  });

  it("starts the audit on the current billing period and lists the org's unassigned charges so members add up", async () => {
    const { fetch, settle, user, openAudit } = await mountBilling("audit");
    const byMember = within(screen.getByRole("region", { name: "By member" }));
    expect(
      byMember.getAllByRole("listitem").map((row) => row.textContent?.trim())
    ).toEqual([
      "Lin31,500 credits (54%)",
      "Alex13,500 credits (23%)",
      "Organization / Swarm (unassigned)13,500 credits (23%)",
    ]);
    expect(screen.queryByRole("table", { name: "Usage audit" })).toBeNull();
    await openAudit();
    expect(screen.queryByRole("region", { name: "By member" })).toBeNull();
    const range = screen.getByRole("button", { name: /Date range/ });
    expect(range).toHaveTextContent("Current billing period");
    // The period's days sit with the total, where the select has no room for them.
    const days = /^[A-Z][a-z]{2} \d.*\s–\s.*\d{4}$/u;
    expect(screen.getByText(days)).toBeInTheDocument();
    // No range asked for: the server reads the org's billing period.
    const first = new URL(
      String(
        fetch.mock.calls.find(([input]) => String(input).includes("/usage-audit"))?.[0]
      ),
      "https://teams.example.com"
    );
    expect(first.searchParams.has("from")).toBe(false);

    const audit = within(screen.getByRole("table", { name: "Usage audit" }));
    expect(audit.getAllByText("Organization / Swarm (unassigned)")).not.toHaveLength(0);

    // The other windows stay one choice away, and the period comes back.
    await user.click(range);
    await user.click(screen.getByRole("option", { name: "Last 30 days" }));
    await settle();
    expect(
      new URL(
        String(fetch.mock.calls.at(-1)?.[0]),
        "https://teams.example.com"
      ).searchParams.has("from")
    ).toBe(true);
    expect(screen.queryByText(days)).toBeNull();
    await user.click(screen.getByRole("button", { name: /Date range/ }));
    await user.click(screen.getByRole("option", { name: /Current billing period/ }));
    await settle();
    expect(screen.getByRole("button", { name: /Date range/ })).toHaveTextContent(
      /Current billing period/
    );
    expect(screen.getByText(days)).toBeInTheDocument();
  });

  it("folds members past the first five into one row, so the member rows add up to the total", () => {
    const rows = [7, 6, 5, 4, 3, 2, 1].map((dollars, index) =>
      memberRow(`m${index}`, dollars)
    );
    const total = { ...memberRow(null, 30), row_count: 8 };
    const breakdown = memberBreakdown([...rows, memberRow(null, 2)], total);
    expect(breakdown.map((line) => line.label)).toEqual([
      "Member m0",
      "Member m1",
      "Member m2",
      "Member m3",
      "Member m4",
      "Other members",
      "Organization / Swarm (unassigned)",
    ]);
    expect(breakdown.reduce((sum, line) => sum + line.amount, 0)).toBe(30_000_000);
  });

  it("shows a forbidden state on a member deep link without fetching billing data", async () => {
    window.history.replaceState(null, "", "/orgs/acme/settings/billing");
    const org = { slug: "acme", name: "Acme Corp" };
    const fetch = vi.fn<typeof globalThis.fetch>(async () =>
      Response.json({
        ok: true,
        data: {
          user: { id: "lin", name: "Lin", email: "lin@example.com" },
          orgs: [org],
          org: { ...org, role: "member" },
          capabilities: {
            operations: false,
            triage: false,
            data_policy: false,
            meetings: false,
            daily_brief: false,
            settings: false,
          },
          projects: [],
        },
      })
    );
    const api = createBftApi({ fetch });
    render(
      <ApiContext value={api}>
        <App />
      </ApiContext>
    );
    await flush();
    expect(screen.getByRole("heading", { name: "Admins only" })).toBeVisible();
    expect(screen.queryByRole("link", { name: "Billing & audit" })).toBeNull();
    expect(
      fetch.mock.calls.every(([input]) => !String(input).includes("/billing/"))
    ).toBe(true);
  });

  it("hides Add credits while billing overview is loading", async () => {
    const never = new Promise<Response>(() => {});
    const fetch = vi.fn<typeof globalThis.fetch>((input) => {
      const url = String(input);
      if (url.includes("/billing/overview")) return never;
      if (url.includes("/billing/controls"))
        return Promise.resolve(ok(billingDemoControls()));
      if (url.includes("/billing/audit"))
        return Promise.resolve(ok(billingDemoAudit(new URLSearchParams())));
      return Promise.resolve(ok({ connects: [], members: [] }));
    });
    const api = createBftApi({ fetch });
    render(
      <ApiContext value={api}>
        <SettingsBillingPage org="loading-org" swarms={billingDemoSwarms} />
      </ApiContext>
    );
    await flush();
    expect(screen.queryByRole("button", { name: "Add credits" })).toBeNull();
  });

  it("shows temporary top-up unavailable notice instead of Team Workspace for managed CFT orgs", async () => {
    overviewByOrg.set("managed-no-topup", {
      ...billingDemoOverview(),
      topup_available: false,
    });
    generalByOrg.set("managed-no-topup", {
      billing: null,
      billing_policy: {
        mode: "managed",
        billing_tier: "managed_cft",
        can_topup: false,
      },
      organization: {
        name: "Acme Corp",
        slug: "managed-no-topup",
        icon: null,
        default_locale: "en",
      },
      locale_options: [],
      cli: {
        api_base_url: "https://salix.example.com",
        install_command: "curl -fsSL https://comma.surf/install.sh | sh",
        login_command: "bft login",
        sessions: [],
      },
    });
    await (await mountBilling("managed-no-topup")).openPayment();
    expect(screen.getByRole("heading", { name: "Credit top-ups" })).toBeVisible();
    expect(
      screen.getByText(
        "Credit top-ups are currently unavailable for this organization. Any remaining prepaid balance stays usable."
      )
    ).toBeVisible();
    expect(
      screen.queryByRole("heading", { name: "Team Workspace subscription" })
    ).toBeNull();
    expect(screen.queryByRole("button", { name: "Add credits" })).toBeNull();
    expect(screen.queryByRole("heading", { name: "Auto top-up" })).toBeNull();
  });

  it("distinguishes unlaunched, unavailable, unsubscribed, and pending_target self-serve states", async () => {
    const subscribedDescription =
      "This organization uses the self-serve $80 / seat / month subscription. New manual and automatic credit top-ups are disabled; any remaining prepaid balance stays usable.";
    const scenarios = [
      {
        org: "ss-unlaunched",
        policy: {
          mode: "unmanaged",
          billing_tier: "self_serve",
          billing_unavailable: false,
          can_manage_seats: false,
        },
        text: "Self-serve Team Workspace billing is not enabled for this workspace yet.",
        expectSubscribedDescription: false,
      },
      {
        org: "ss-unavailable",
        policy: {
          mode: "unmanaged",
          billing_tier: "self_serve",
          billing_unavailable: true,
          can_manage_seats: true,
        },
        text: "Seat and subscription status is temporarily unavailable.",
        expectSubscribedDescription: false,
      },
      {
        org: "ss-unsubscribed",
        policy: {
          mode: "unmanaged",
          billing_tier: "self_serve",
          purchased_seats: 0,
          occupied_seats: 2,
          remaining_seats: 0,
          subscription_status: null,
          billing_unavailable: false,
          can_manage_seats: true,
        },
        text: "No active Team Workspace subscription yet.",
        expectSubscribedDescription: false,
      },
      {
        org: "ss-active-zero-seats",
        policy: {
          mode: "unmanaged",
          billing_tier: "self_serve",
          purchased_seats: 0,
          occupied_seats: 2,
          remaining_seats: 0,
          pending_target: 4,
          subscription_status: "active",
          billing_unavailable: false,
          can_manage_seats: true,
        },
        text: "Seat update in progress: targeting 4 seats.",
        expectSubscribedDescription: false,
        extraAssertions: () => {
          expect(
            screen.queryByText("No active Team Workspace subscription yet.")
          ).toBeNull();
          expect(
            screen.getByText(/2 occupied \/ 0 purchased seats \(0 remaining\)/)
          ).toBeVisible();
          expect(screen.getByText("Subscription status: active")).toBeVisible();
        },
      },
      {
        org: "ss-pending-target",
        policy: {
          mode: "unmanaged",
          billing_tier: "self_serve",
          purchased_seats: 5,
          occupied_seats: 3,
          remaining_seats: 2,
          pending_target: 8,
          subscription_status: "active",
          billing_unavailable: false,
          can_manage_seats: true,
        },
        text: "Seat update in progress: targeting 8 seats.",
        expectSubscribedDescription: true,
      },
    ];
    for (const s of scenarios) {
      overviewByOrg.set(s.org, {
        ...billingDemoOverview(),
        topup_available: false,
      });
      generalByOrg.set(s.org, {
        billing: null,
        billing_policy: s.policy,
        organization: {
          name: "Acme Corp",
          slug: s.org,
          icon: null,
          default_locale: "en",
        },
        locale_options: [],
        cli: {
          api_base_url: "https://salix.example.com",
          install_command: "curl -fsSL https://comma.surf/install.sh | sh",
          login_command: "bft login",
          sessions: [],
        },
      });
      await (await mountBilling(s.org)).openPayment();
      expect(screen.getByText(s.text)).toBeVisible();
      if (s.expectSubscribedDescription) {
        expect(screen.getByText(subscribedDescription)).toBeVisible();
      } else {
        expect(screen.queryByText(subscribedDescription)).toBeNull();
      }
      s.extraAssertions?.();
      cleanup();
    }
  });

  it("hides Add credits and Auto top-up when topup_available is omitted from overview", async () => {
    const { topup_available: _, ...overviewWithoutFlag } = billingDemoOverview();
    overviewByOrg.set("omitted-topup-org", overviewWithoutFlag);
    await mountBilling("omitted-topup-org");
    expect(screen.getByRole("region", { name: "Available balance" })).toHaveTextContent(
      "642,500 credits"
    );
    expect(screen.queryByRole("button", { name: "Add credits" })).toBeNull();
    expect(screen.queryByRole("heading", { name: "Auto top-up" })).toBeNull();
    expect(
      screen.queryByRole("heading", { name: "Team Workspace subscription" })
    ).toBeNull();
  });

  it("hides new top-ups and auto top-up for self-serve Team Workspace while keeping prepaid balance visible", async () => {
    overviewByOrg.set("self-serve-org", {
      ...billingDemoOverview(),
      topup_available: false,
    });
    generalByOrg.set("self-serve-org", {
      billing: null,
      billing_policy: {
        mode: "unmanaged",
        billing_tier: "self_serve",
        member_count: 3,
        purchased_seats: 5,
        occupied_seats: 3,
        remaining_seats: 2,
        subscription_status: "active",
        can_invite: true,
        can_topup: false,
        can_manage_seats: true,
      },
      organization: {
        name: "Acme Corp",
        slug: "self-serve-org",
        icon: null,
        default_locale: "en",
      },
      locale_options: [],
      cli: {
        api_base_url: "https://salix.example.com",
        install_command: "curl -fsSL https://comma.surf/install.sh | sh",
        login_command: "bft login",
        sessions: [],
      },
    });
    const payment = await mountBilling("self-serve-org");
    expect(screen.getByRole("region", { name: "Available balance" })).toHaveTextContent(
      "642,500 credits"
    );
    expect(screen.getByText("142,500 credits expiring")).toBeVisible();
    await payment.openPayment();
    expect(
      screen.getByRole("heading", { name: "Team Workspace subscription" })
    ).toBeVisible();
    expect(
      screen.getByText(/3 occupied \/ 5 purchased seats \(2 remaining\)/)
    ).toBeVisible();
    expect(screen.getByText("Subscription status: active")).toBeVisible();
    expect(screen.queryByRole("button", { name: "Add credits" })).toBeNull();
    expect(screen.queryByRole("heading", { name: "Auto top-up" })).toBeNull();
  });
});
