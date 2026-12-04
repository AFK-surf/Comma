import { flush } from "@comma/test-utils/fake-clock";
import { settle as waitForResponse } from "@comma/test-utils/settle";
import { testEpoch } from "@comma/test-utils/test-clock";
import { act, cleanup, render, screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { afterEach, describe, expect, it, vi } from "vitest";
import { createBftApi } from "./api";
import { App } from "./App";
import type { BillingOverview } from "./billingApi";
import {
  billingDemoOverview,
  billingDemoSwarms,
  billingMockReply,
} from "./billingMock";
import { ApiContext } from "./resource";
import { memberBreakdown } from "./SettingsBillingAudit";
import { SettingsBillingPage } from "./SettingsBillingPage";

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
    user: userEvent.setup({ advanceTimers: vi.advanceTimersByTime }),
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
    const balance = within(screen.getByRole("region", { name: "Available balance" }));
    expect(balance.getByText("$642.50")).toBeVisible();
    expect(balance.getByText("Includes $142.50 in expiring credits")).toBeVisible();

    await user.click(screen.getByRole("button", { name: "Add credits" }));
    const dialog = within(screen.getByRole("dialog", { name: "Add credits" }));
    const amount = dialog.getByRole("textbox", { name: "Amount" });
    const checkout = dialog.getByRole("button", { name: "Pay with Stripe" });
    expect(checkout).toBeEnabled();
    await user.clear(amount);
    await user.type(amount, "4.99");
    expect(checkout).toBeDisabled();
    await user.clear(amount);
    await user.type(amount, "50000.01");
    expect(checkout).toBeDisabled();
    await user.click(dialog.getByRole("button", { name: "$25" }));
    expect(amount).toHaveValue("25");
    await user.clear(amount);
    await user.type(amount, "27.15");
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
    const { request, redirect, settle, user } = await mountBilling("no-card", {
      has_payment_method: false,
      brand: null,
      last4: null,
    });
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
    const { request, settle, user } = await mountBilling("low-balance");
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
        "When the balance falls below $50, add $100, up to $500 a month."
      )
    ).toBeVisible();
    const balance = within(screen.getByRole("region", { name: "Available balance" }));
    expect(balance.getByText("$100.00")).toBeVisible();
    const history = within(screen.getByRole("table", { name: "Recent top-ups" }));
    expect(history.getByText("$100.00")).toBeVisible();
  });

  it("does not promise a charge when this month's top-ups already reach the limit", async () => {
    window.history.replaceState(null, "", "/?billing-state=low-balance");
    // Every test starts at testEpoch: a top-up then is this month's.
    const charged = new Date(testEpoch).toISOString();
    const { user } = await mountBilling("capped", undefined, [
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
    await user.click(screen.getByRole("button", { name: "Turn on" }));
    const dialog = within(screen.getByRole("dialog", { name: "Turn on auto top-up" }));
    expect(dialog.getByRole("button", { name: "Turn on" })).toBeEnabled();
    expect(dialog.queryByRole("button", { name: /charge/ })).toBeNull();
  });

  it("shows a saved card when Stripe does not provide its brand or last four digits", async () => {
    await mountBilling("card-on-file", {
      has_payment_method: true,
      brand: null,
      last4: null,
    });
    expect(screen.getByText("Saved card")).toBeVisible();
    expect(screen.getByRole("button", { name: "Change card" })).toBeEnabled();
  });

  it("explains a paused top-up, changes the card, turns it back on, and off", async () => {
    const { fetch, redirect, settle, user } = await mountBilling("resume");
    expect(screen.getByText("Paused. Card declined.")).toBeVisible();
    const history = within(screen.getByRole("table", { name: "Recent top-ups" }));
    expect(history.getByText("Card declined")).toBeVisible();
    expect(screen.getByText("Visa •••• 4242")).toBeVisible();
    await user.click(screen.getByRole("button", { name: "Change card" }));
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
        "When the balance falls below $50, add $100, up to $500 a month."
      )
    ).toBeVisible();

    // Turning off keeps the saved amounts, not an edit that was never saved.
    await user.click(screen.getByRole("button", { name: "Edit" }));
    const edit = within(screen.getByRole("dialog", { name: "Edit auto top-up" }));
    const amount = edit.getByRole("textbox", { name: "Top-up amount" });
    await user.clear(amount);
    await user.type(amount, "250");
    await user.click(edit.getByRole("button", { name: "Turn off" }));
    await settle();
    expect(patches()).toEqual([
      { enabled: true, ...rule },
      { enabled: false, ...rule },
    ]);
    expect(screen.getByRole("button", { name: "Turn on" })).toBeVisible();
  });

  it("clears a spend cap and saves alert targets for email, Slack, Feishu, and Lark", async () => {
    const { request, settle, user } = await mountBilling("controls");
    const cap = screen.getByRole("textbox", { name: "Daily cap" });
    expect(cap).toHaveValue("150");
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
    expect(screen.getByRole("textbox", { name: "Daily cap" })).toHaveValue("");
    expect(screen.getByText("Saved")).toBeVisible();
  });

  it("shows a bad cap on its field and leaves alert percentages alone without caps", async () => {
    const { request, settle, user } = await mountBilling("caps");
    const daily = screen.getByRole("textbox", { name: "Daily cap" });
    await user.clear(daily);
    await user.type(daily, "0");
    await user.click(screen.getByRole("button", { name: "Save" }));
    expect(
      screen.getByText("Enter an amount above $0, or leave it blank for no cap.")
    ).toBeVisible();
    expect(request("/controls", "PATCH")).toBeUndefined();

    // Percentages of no cap do nothing: a bad value no longer blocks the save.
    const thresholds = screen.getByRole("textbox", { name: "Alert at (% of cap)" });
    await user.clear(thresholds);
    await user.type(thresholds, "abc");
    await user.clear(daily);
    await user.clear(screen.getByRole("textbox", { name: "Monthly cap" }));
    expect(screen.queryByRole("textbox", { name: "Alert at (% of cap)" })).toBeNull();
    await user.click(screen.getByRole("button", { name: "Save" }));
    await settle();
    expect(JSON.parse(String(request("/controls", "PATCH")?.body))).toEqual({
      daily_spend_cap_credits: null,
      monthly_spend_cap_credits: null,
    });
  });

  it("pages the audit, applies its source filter at once, and downloads with the applied filters", async () => {
    const { fetch, settle, user } = await mountBilling("audit");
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
    const { fetch, settle, user } = await mountBilling("audit");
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

    const byMember = within(screen.getByRole("region", { name: "By member" }));
    expect(byMember.getAllByRole("listitem").map((row) => row.textContent)).toEqual([
      "Lin$31.50",
      "Alex$13.50",
      "Organization / Swarm (unassigned)$13.50",
    ]);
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
    expect(breakdown.reduce((sum, line) => sum + Number(line.amount), 0)).toBe(30);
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
});
