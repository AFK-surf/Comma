import { flush } from "@comma/test-utils/fake-clock";
import { settle as waitForResponse } from "@comma/test-utils/settle";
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
import { SettingsBillingPage } from "./SettingsBillingPage";

afterEach(() => {
  cleanup();
  window.history.replaceState(null, "", "/");
});

const checkoutUrl = "https://checkout.stripe.com/example";
const portalUrl = "https://billing.stripe.com/example";

async function mountBilling(
  org: string,
  paymentMethod?: BillingOverview["payment_method"]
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
    if (endpoint === "/overview" && paymentMethod) {
      const demo = billingDemoOverview();
      demo.payment_method = paymentMethod;
      demo.auto_topup = { ...demo.auto_topup, paused_reason: null, paused_at: null };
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

describe("CFT Billing & audit", () => {
  it("summarizes the pool and validates the custom top-up before going to Stripe", async () => {
    const { request, redirect, settle, user } = await mountBilling("topup");
    expect(screen.getByText("$642.50")).toBeVisible();
    expect(screen.getByText("$142.50")).toBeVisible();
    expect(screen.getByText("$500.00")).toBeVisible();
    expect(screen.getByText("642,500,000 credits")).toBeVisible();

    await user.click(screen.getByRole("button", { name: "Add credits" }));
    const dialog = within(screen.getByRole("dialog", { name: "Add credits" }));
    const amount = dialog.getByRole("textbox", { name: "Amount (USD)" });
    const checkout = dialog.getByRole("button", { name: "Continue to Stripe" });
    await user.type(amount, "4.99");
    expect(checkout).toBeDisabled();
    await user.clear(amount);
    await user.type(amount, "50000.01");
    expect(checkout).toBeDisabled();
    await user.click(dialog.getByRole("button", { name: "$25.00" }));
    expect(amount).toHaveValue("25");
    await user.clear(amount);
    await user.type(amount, "27.15");
    await user.click(
      dialog.getByRole("checkbox", { name: "Save this card for automatic top-ups" })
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

  it("opens hosted card setup when no card exists and blocks enabling automatic top-ups", async () => {
    const { request, redirect, settle, user } = await mountBilling("no-card", {
      has_payment_method: false,
      brand: null,
      last4: null,
    });
    expect(screen.getByText("No card saved")).toBeVisible();
    expect(screen.getByLabelText("Enable automatic top-ups")).toBeDisabled();
    await user.click(screen.getByRole("button", { name: "Add card" }));
    await settle();
    expect(redirect).toHaveBeenCalledWith(checkoutUrl);
    expect(request("/setup-checkout", "POST")?.body).toBe("{}");
  });

  it("shows a saved card when Stripe does not provide its brand or last four digits", async () => {
    await mountBilling("card-on-file", {
      has_payment_method: true,
      brand: null,
      last4: null,
    });
    expect(screen.getByText("Card on file")).toBeVisible();
    expect(screen.getByRole("button", { name: "Stripe billing portal" })).toBeEnabled();
  });

  it("shows a failed charge, opens the billing portal, and lets an admin resume", async () => {
    const { request, redirect, settle, user } = await mountBilling("resume");
    expect(screen.getByText(/Automatic top-ups are paused/)).toBeVisible();
    expect(screen.getByText(/visa •••• 4242/i)).toBeVisible();
    await user.click(screen.getByRole("button", { name: "Stripe billing portal" }));
    await settle();
    expect(redirect).toHaveBeenCalledWith(portalUrl);
    await user.click(screen.getByRole("button", { name: "Resume automatic top-ups" }));
    await settle();
    expect(screen.getByLabelText("Enable automatic top-ups")).toBeChecked();
    expect(screen.queryByText(/Automatic top-ups are paused/)).toBeNull();
    expect(JSON.parse(String(request("/auto-topup", "PATCH")?.body))).toEqual({
      enabled: true,
      threshold_credits: 50_000_000,
      amount_credits: 100_000_000,
      monthly_cap_credits: 500_000_000,
    });
  });

  it("clears a spend cap and saves alert targets for email, Slack, Feishu, and Lark", async () => {
    const { request, settle, user } = await mountBilling("controls");
    const cap = screen.getByRole("textbox", { name: "Daily spend cap (USD)" });
    expect(cap).toHaveValue("150");
    await user.clear(cap);
    const addresses = screen.getByRole("textbox", {
      name: "Additional email recipients",
    });
    await user.clear(addresses);
    await user.type(addresses, "lin@example.com");
    await user.click(screen.getByRole("switch", { name: "Slack" }));
    await user.click(screen.getByRole("switch", { name: "Feishu" }));
    await user.click(screen.getByRole("switch", { name: "Lark" }));

    for (const channel of ["Feishu", "Lark"]) {
      const group = within(screen.getByRole("group", { name: channel }));
      for (const [label, option] of [
        ["Swarm", "Support Desk"],
        ["Bot connection", "Billing alerts"],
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
    await user.click(screen.getByRole("button", { name: "Save spend controls" }));
    await settle();
    expect(request("/controls", "PATCH")).toBeDefined();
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
    expect(screen.getByText("/ No cap")).toBeVisible();
  });

  it("pages the audit, applies its source filter, and downloads with the applied filters", async () => {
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
    await user.click(screen.getByRole("button", { name: /All sources Source/ }));
    await user.click(screen.getByRole("option", { name: "Team Workspace" }));
    await user.click(screen.getByRole("button", { name: "Apply filters" }));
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
