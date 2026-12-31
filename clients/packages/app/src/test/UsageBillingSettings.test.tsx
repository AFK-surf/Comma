import userEvent from "@testing-library/user-event";
import { CommaI18nProvider } from "@comma/i18n/react";
import { SettingsPanel } from "@comma/ui/components/settings-panel";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { act, render, screen, waitFor, within } from "@comma/test-utils/render";
import { afterEach, describe, expect, it, vi } from "vitest";
import { useUsageBillingCategory } from "../components/billing/useUsageBillingCategory";
import { openNativePlatformExternalUrlFromUserAction } from "../nativePlatformActions";

vi.mock("../nativePlatformActions", () => ({
  openNativePlatformExternalUrl: vi.fn(async () => undefined),
  openNativePlatformExternalUrlFromUserAction: vi.fn(
    async (resolveUrl: () => Promise<string>) => {
      await resolveUrl();
    }
  ),
}));

const analytics = vi.hoisted(() => ({ capture: vi.fn() }));
vi.mock("../analytics/client", async (original) => ({
  ...(await original<typeof import("../analytics/client")>()),
  captureCommaBilling: analytics.capture,
}));

afterEach(() => {
  window.location.hash = "";
  analytics.capture.mockReset();
});

/** Render the category's settings panel and overlay. */
function UsageBilling() {
  const category = useUsageBillingCategory(true);
  return (
    <>
      <SettingsPanel sections={[...category.sections]} title={category.label} />
      {category.overlay}
    </>
  );
}

type Summary = ReturnType<typeof billingSummary>;

/** The page over a core that says `value` for `billing` and answers calls with `calls`. */
function renderUsageBilling(
  value: unknown,
  calls: (name: string, params: Record<string, unknown>) => unknown = () => null
) {
  const seen: [string, Record<string, unknown>][] = [];
  const core = createScriptedCore({
    values: (topic) => (topic.topic === "billing" ? value : undefined),
    calls: (name, params) => {
      seen.push([name, params as Record<string, unknown>]);
      return calls(name, params as Record<string, unknown>);
    },
  });
  render(
    core.wrap(
      <CommaI18nProvider>
        <UsageBilling />
      </CommaI18nProvider>
    )
  );
  return {
    core,
    seen,
    named: (name: string) => seen.filter(([n]) => n === name).map(([, p]) => p),
  };
}

function ready(summary: Summary, plans: unknown[] = [], allowance: unknown = null) {
  return {
    status: "ready",
    workspace: { id: "workspace-1", name: "Personal" },
    plans,
    summary,
    allowance,
  };
}

const valuePlan = {
  plan_key: "comma_value_v1",
  package_code: "comma_value",
  package_version: "v1",
  mode: "subscription" as const,
  name: "Comma Value",
  currency: "usd",
  amount_minor: 2_000,
  grant_credits: 20_000_000,
  billing_period: "month",
  grant_period: "current_period",
};
const proPlan = {
  plan_key: "comma_pro_v1",
  package_code: "comma_pro",
  package_version: "v1",
  mode: "subscription" as const,
  name: "Comma Pro",
  currency: "usd",
  amount_minor: 6_000,
  grant_credits: 60_000_000,
  billing_period: "month",
  grant_period: "current_period",
};
const valueAnnualPlan = {
  ...valuePlan,
  plan_key: "comma_value_annual_v1",
  package_version: "2026-09-annual",
  amount_minor: 20_000,
  billing_period: "year",
};
const topupPack = {
  plan_key: "comma_topup_700",
  package_code: "comma_topup",
  package_version: "v1",
  mode: "payment" as const,
  name: "700 credits",
  currency: "usd",
  amount_minor: 900,
  grant_credits: 700_000,
};
describe("useUsageBillingCategory", () => {
  it("shows an empty catalog without unavailable subscription controls", async () => {
    renderUsageBilling(ready(billingSummary({ current_credits: 20000000 })));
    expect(await screen.findByText("20,000")).toBeVisible();
    expect(screen.getByText("No subscription")).toBeVisible();
    expect(screen.queryByRole("button", { name: "Manage" })).not.toBeInTheDocument();
    // Nothing in the catalog can size the balance, so no meter claims to.
    expect(screen.queryByRole("progressbar")).not.toBeInTheDocument();
    expect(screen.getByText("No subscription plans available.")).toBeVisible();
    expect(screen.queryByRole("button", { name: "Monthly" })).not.toBeInTheDocument();
    // Nothing is sold as a pack: no packs card at all.
    expect(screen.queryByText("No credit packs available.")).not.toBeInTheDocument();
  });

  it.each([
    ["default", { "llm:*": "0.8" }, "0.8"],
    ["override", { "llm:*": "1" }, "1"],
    ["empty policy", {}, "1"],
    ["older server", undefined, "0.8"],
  ] as const)(
    "shows the %s sale multiplier on the Pro plan",
    async (_, multipliers, multiplier) => {
      const plan = {
        ...proPlan,
        package_version: "2027-01-monthly",
        amount_minor: 10_000,
        grant_credits: 100_000_000,
        credit_multipliers: multipliers,
      };
      renderUsageBilling(ready(billingSummary(), [plan]));
      expect(
        await screen.findByText(
          `$100.00 / month + tax · 100,000 credits / month · Flagship models at ${multiplier}×`
        )
      ).toBeVisible();
    }
  );

  it.each([80_000, 0, undefined])(
    "shows held and available credits only in the balance dialog when held is %s",
    async (held) => {
      const current = 100_000;
      renderUsageBilling(
        ready(
          billingSummary({
            current_credits: current,
            held_credits: held,
            available_credits: current - (held ?? 0),
          })
        )
      );
      expect(await screen.findByText("100")).toBeVisible();
      expect(
        screen.queryByText("Credits held for tasks in progress")
      ).not.toBeInTheDocument();
      expect(screen.queryByText("Available balance")).not.toBeInTheDocument();
      await userEvent.click(screen.getByRole("button", { name: "View details" }));
      const details = within(
        await screen.findByRole("dialog", { name: "Credit balance details" })
      );
      if (held) {
        expect(details.getByText("Credits held for tasks in progress")).toBeVisible();
        expect(details.getByText("80 credits")).toBeVisible();
        expect(details.getByText("Available balance")).toBeVisible();
        expect(details.getByText("20 credits")).toBeVisible();
      } else {
        expect(
          details.queryByText("Credits held for tasks in progress")
        ).not.toBeInTheDocument();
        expect(details.queryByText("Available balance")).not.toBeInTheDocument();
      }
    }
  );

  it("shows credits that pay only for sandboxes and storage apart from the balance", async () => {
    const page = renderUsageBilling(
      ready(
        billingSummary({
          current_credits: 12_000,
          non_llm_credits: 4_500_000,
          non_llm_credits_expires_at: "2026-12-01T00:00:00Z",
        })
      )
    );
    expect(await screen.findByText("12")).toBeVisible();
    expect(screen.queryByText(/4,500 credits/)).not.toBeInTheDocument();
    await userEvent.click(screen.getByRole("button", { name: "View details" }));
    const details = within(
      await screen.findByRole("dialog", { name: "Credit balance details" })
    );
    expect(details.getByText("Cloud sandboxes and storage")).toBeVisible();
    expect(details.getByText(/^4,500 credits/)).toBeVisible();
    act(() =>
      page.core.emit("billing", ready(billingSummary({ current_credits: 12_000 })))
    );
    await waitFor(() =>
      expect(details.queryByText("Cloud sandboxes and storage")).not.toBeInTheDocument()
    );
  });

  it("says billing is unavailable when the core could read nothing, and reads again on entering", async () => {
    const page = renderUsageBilling({ status: "unavailable" });
    expect(
      (
        await screen.findAllByText(
          "Billing is temporarily unavailable. Try again shortly."
        )
      )[0]
    ).toBeVisible();
    // No workspace was read, yet entering asks for the plans and the balance again.
    await waitFor(() => expect(page.named("billing.refresh")).toEqual([{}]));
  });

  it("tells the core of a billing return, even one that arrives while the category is open", async () => {
    window.location.hash = "#/settings?category=usage-billing&billing-return=success";
    const page = renderUsageBilling(ready(billingSummary()));
    await waitFor(() =>
      expect(page.named("billing.returned")).toEqual([{ workspace: "workspace-1" }])
    );
    // Read once, the parameter leaves the hash so the next return changes it again.
    expect(window.location.hash).toBe("#/settings?category=usage-billing");

    // Electron's return moves the hash in place; the page does not reload.
    act(() => {
      window.location.hash = "#/settings?category=usage-billing&billing-return=portal";
      window.dispatchEvent(new HashChangeEvent("hashchange"));
    });
    await waitFor(() => expect(page.named("billing.returned")).toHaveLength(2));
    // A cancelled checkout reads nothing again.
    act(() => {
      window.location.hash = "#/settings?category=usage-billing&billing-return=cancel";
      window.dispatchEvent(new HashChangeEvent("hashchange"));
    });
    await act(async () => {});
    expect(page.named("billing.returned")).toHaveLength(2);
    // This app opened no checkout: a return to a web checkout is not its funnel step.
    expect(
      analytics.capture.mock.calls.filter(
        ([event]) => event === "comma_billing_returned"
      )
    ).toHaveLength(0);
  });

  it("reports each payment funnel step it sees: entry, checkout request, failures and return", async () => {
    window.location.hash = "#/settings?category=usage-billing&from=out_of_credits";
    let refuse = false;
    renderUsageBilling(ready(billingSummary(), [valuePlan]), (name) => {
      if (name !== "billing.checkout") return null;
      if (refuse) throw Object.assign(new Error("refused"), { code: "conflict" });
      return { url: "https://checkout.stripe.com/test" };
    });
    await waitFor(() =>
      expect(analytics.capture).toHaveBeenCalledWith("comma_billing_opened", {
        billing_entry: "out_of_credits",
      })
    );
    // The entry is read once, so a later open of the page is Settings itself.
    expect(window.location.hash).toBe("#/settings?category=usage-billing");

    await userEvent.click(await screen.findByRole("button", { name: "Subscribe" }));
    expect(analytics.capture).toHaveBeenCalledWith("comma_checkout_requested", {
      plan_key: "comma_value_v1",
    });

    refuse = true;
    await userEvent.click(screen.getByRole("button", { name: "Subscribe" }));
    await waitFor(() =>
      expect(analytics.capture).toHaveBeenCalledWith("comma_checkout_open_failed", {
        plan_key: "comma_value_v1",
        error_kind: "request_failed",
      })
    );

    // The server created this checkout, so only the browser can say why it did not open.
    refuse = false;
    vi.mocked(openNativePlatformExternalUrlFromUserAction).mockImplementationOnce(
      async (resolveUrl) => {
        await resolveUrl();
        throw new Error("no browser");
      }
    );
    await userEvent.click(await screen.findByRole("button", { name: "Subscribe" }));
    await waitFor(() =>
      expect(analytics.capture).toHaveBeenCalledWith("comma_checkout_open_failed", {
        plan_key: "comma_value_v1",
        error_kind: "open_failed",
      })
    );

    // A notice followed while the page is open opens nothing new, and its entry leaves.
    act(() => {
      window.location.hash = "#/settings?category=usage-billing&from=credit_warning";
      window.dispatchEvent(new HashChangeEvent("hashchange"));
    });
    expect(window.location.hash).toBe("#/settings?category=usage-billing");
    expect(
      analytics.capture.mock.calls.filter(([event]) => event === "comma_billing_opened")
    ).toHaveLength(1);

    // A cancelled checkout reads nothing again, but it is a step of the funnel.
    act(() => {
      window.location.hash = "#/settings?category=usage-billing&billing-return=cancel";
      window.dispatchEvent(new HashChangeEvent("hashchange"));
    });
    expect(analytics.capture).toHaveBeenCalledWith("comma_billing_returned", {
      state: "cancel",
    });
  });

  it("reports a return on the web once the checkout window has closed", async () => {
    renderUsageBilling(ready(billingSummary(), [valuePlan]), (name) =>
      name === "billing.checkout" ? { url: "https://checkout.stripe.com/test" } : null
    );
    // The web's checkout opens in a window of its own; the desktop app has none.
    const checkout = { closed: false };
    vi.mocked(openNativePlatformExternalUrlFromUserAction).mockImplementationOnce(
      async (resolveUrl) => {
        await resolveUrl();
        return checkout as Window;
      }
    );
    await userEvent.click(await screen.findByRole("button", { name: "Subscribe" }));
    const returns = () =>
      analytics.capture.mock.calls.filter(
        ([event]) => event === "comma_billing_returned"
      );

    // Looking at Comma while the checkout is still open is no return.
    act(() => {
      window.dispatchEvent(new FocusEvent("focus"));
    });
    expect(returns()).toHaveLength(0);

    checkout.closed = true;
    act(() => {
      window.dispatchEvent(new FocusEvent("focus"));
      window.dispatchEvent(new FocusEvent("focus"));
    });
    // The web cannot tell a paid checkout from a closed one: the event has no state.
    expect(returns()).toEqual([["comma_billing_returned"]]);
  });

  it("asks the core to read the balance again on entering and when the window regains focus", async () => {
    const page = renderUsageBilling(ready(billingSummary({ current_credits: 12_000 })));
    expect(await screen.findByText("12")).toBeVisible();
    // Entering reads all of it, as a topic start does: the menu-bar item can
    // hold the topic, which then reads nothing as the page opens.
    await waitFor(() => expect(page.named("billing.refresh")).toEqual([{}]));
    act(() => {
      window.dispatchEvent(new FocusEvent("focus"));
    });
    await waitFor(() =>
      expect(page.named("billing.refresh")).toEqual([{}, { workspace: "workspace-1" }])
    );
    // The core's newer balance is what shows.
    act(() =>
      page.core.emit("billing", ready(billingSummary({ current_credits: 712_000 })))
    );
    expect(await screen.findByText("712")).toBeVisible();
  });

  it("lists subscription plans, opens the pack picker, and redeems a code", async () => {
    const page = renderUsageBilling(
      ready(billingSummary({ current_credits: 12_000 }), [
        valuePlan,
        topupPack,
        valueAnnualPlan,
      ]),
      (name) =>
        name === "billing.checkout" ? { url: "https://checkout.stripe.com/test" } : null
    );

    expect(await screen.findByText("12")).toBeInTheDocument();
    expect(screen.getByRole("region", { name: "Credits balance" })).toBeVisible();

    expect(screen.getByRole("heading", { name: "Subscription plans" })).toBeVisible();
    expect(screen.getByText("Comma Value")).toBeInTheDocument();
    expect(
      screen.getByText("$20.00 / month + tax · 20,000 credits ($20) every month")
    ).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Subscribe" })).toBeInTheDocument();
    await userEvent.click(screen.getByRole("button", { name: "Annual" }));
    expect(
      screen.getByText("$200.00 / year + tax · 20,000 credits ($20) every month")
    ).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "Subscribe" })).toBeInTheDocument();

    expect(screen.getByRole("heading", { name: "Buy credits" })).toBeVisible();
    await userEvent.click(screen.getByRole("button", { name: "View credit packs" }));
    const packs = within(
      await screen.findByRole("dialog", { name: "View credit packs" })
    );
    expect(packs.getByRole("button", { name: "$9.00 · 700 credits" })).toHaveAttribute(
      "aria-pressed",
      "true"
    );
    expect(packs.getByText(/Estimated expiry:/)).toBeVisible();
    await userEvent.click(packs.getByRole("button", { name: "Pay $9.00" }));
    await waitFor(() => {
      expect(page.named("billing.checkout")).toEqual([
        {
          workspace: "workspace-1",
          plan: "comma_topup_700",
          return: { apiBase: expect.any(String), environment: expect.any(String) },
        },
      ]);
    });

    // Redeeming has a section of its own.
    expect(
      await screen.findByRole("heading", { name: "Redeem credits" })
    ).toBeVisible();
    const codeInput = screen.getByPlaceholderText("COMMA-XXXX-XXXX");
    await userEvent.type(codeInput, " AB ");
    expect(screen.getByRole("button", { name: "Redeem" })).toBeDisabled();
    await userEvent.type(codeInput, "{Enter}");
    expect(page.named("billing.redeem")).toEqual([]);

    await userEvent.clear(codeInput);
    await userEvent.type(codeInput, " ABC ");
    expect(screen.getByRole("button", { name: "Redeem" })).toBeEnabled();
    await userEvent.click(screen.getByRole("button", { name: "Redeem" }));

    await waitFor(() => {
      expect(page.named("billing.redeem")).toEqual([
        { workspace: "workspace-1", code: "ABC" },
      ]);
    });
    expect(
      await screen.findByText("Code redeemed. Your credits are ready.")
    ).toBeInTheDocument();
  });

  it("words a refused redeem by the server's code", async () => {
    renderUsageBilling(ready(billingSummary()), (name) => {
      if (name === "billing.redeem")
        throw Object.assign(new Error("refused"), { code: "redeem_code_expired" });
      return null;
    });
    const codeInput = await screen.findByPlaceholderText("COMMA-XXXX-XXXX");
    await userEvent.type(codeInput, "OLD-CODE");
    await userEvent.click(screen.getByRole("button", { name: "Redeem" }));
    expect(await screen.findByText("That redeem code has expired.")).toBeVisible();
  });

  it("only disables the checkout button that is currently opening", async () => {
    let resolveCheckout!: (session: { url: string }) => void;
    const checkout = new Promise<{ url: string }>((resolve) => {
      resolveCheckout = resolve;
    });
    const page = renderUsageBilling(
      ready(billingSummary({ current_credits: 12_000 }), [valuePlan, proPlan]),
      (name) => (name === "billing.checkout" ? checkout : null)
    );

    const buttons = await screen.findAllByRole("button", { name: "Subscribe" });
    await userEvent.click(buttons[0]!);

    expect(await screen.findByRole("button", { name: "Opening…" })).toBeDisabled();
    expect(screen.getByRole("button", { name: "Subscribe" })).toBeEnabled();
    expect(page.named("billing.checkout")[0]).toMatchObject({
      workspace: "workspace-1",
      plan: "comma_value_v1",
    });

    resolveCheckout({ url: "https://checkout.stripe.com/test" });
    await waitFor(() => {
      expect(screen.getAllByRole("button", { name: "Subscribe" })).toHaveLength(2);
    });
  });

  it("changes the existing subscription when an active subscriber upgrades", async () => {
    const preview = {
      amount_minor: 1_000,
      currency: "usd",
      proration_date: 1780272000,
      current_price_id: "price_value",
      period_end: 1782864000,
      effect: "upgrade" as const,
    };
    const page = renderUsageBilling(
      ready(
        billingSummary({
          current_credits: 20_000_000,
          active_subscription: {
            package_code: "comma_value",
            package_version: "v1",
            source_id: "sub_1",
            status: "active",
          },
        }),
        [valuePlan, proPlan]
      ),
      (name) =>
        name === "billing.previewChange"
          ? { preview, request: "change-1" }
          : name === "billing.change"
            ? { url: "https://billing.stripe.com/test/change" }
            : null
    );

    // The page names the plan you are on (once as status, once in the list)
    // and puts the way to its invoices beside the status.
    expect(await screen.findAllByText("Comma Value")).toHaveLength(2);
    expect(screen.getByText("$20.00 / month · Active")).toBeVisible();
    expect(screen.getByRole("button", { name: "Manage" })).toBeEnabled();

    // The plan you are on is a status, not a dead button.
    expect(screen.getByText("Current plan")).toBeVisible();
    expect(
      screen.queryByRole("button", { name: "Current plan" })
    ).not.toBeInTheDocument();
    await userEvent.click(screen.getByRole("button", { name: "Change plan" }));

    expect(
      await screen.findByRole("dialog", { name: "Switch to Comma Pro?" })
    ).toBeVisible();
    expect(screen.getByText(/Pay \$10.00 now/)).toBeVisible();
    expect(page.named("billing.change")).toEqual([]);
    await userEvent.click(
      screen.getByRole("button", { name: /^Switch to Comma Pro$/ })
    );
    await waitFor(() => {
      expect(page.named("billing.change")).toEqual([
        {
          workspace: "workspace-1",
          plan: "comma_pro_v1",
          preview,
          request: "change-1",
          return: { apiBase: expect.any(String), environment: expect.any(String) },
        },
      ]);
    });
    expect(page.named("billing.checkout")).toEqual([]);
  });

  it("keeps a hidden annual current plan through its historical key", async () => {
    const currentPlan = {
      plan_key: "cue_max_annual_v1",
      package_code: "comma_max",
      package_version: "annual-v1",
      name: "Comma Max",
      mode: "subscription" as const,
      currency: "usd",
      amount_minor: 200_000,
      billing_period: "year",
      grant_period: "current_period",
      grant_credits: 200_000_000,
    };
    const pro = {
      ...currentPlan,
      plan_key: "comma_pro_annual_v1",
      package_code: "comma_pro",
      name: "Comma Pro",
      amount_minor: 60_000,
      grant_credits: 60_000_000,
    };
    const preview = {
      amount_minor: 0,
      currency: "usd",
      effect: "keep_current" as const,
      current_price_id: "price_historical_max",
      proration_date: 1790000000,
      period_end: 1800000000,
    };
    const page = renderUsageBilling(
      ready(
        {
          billing_account_id: "billing-1",
          current_credits: 200_000_000,
          active_grants: [],
          active_subscription: {
            package_code: currentPlan.package_code,
            package_version: currentPlan.package_version,
            status: "active",
            source_id: "sub_hidden",
            plan: currentPlan,
            source_metadata: {
              scheduled_plan: {
                package_code: pro.package_code,
                package_version: pro.package_version,
                effective_at: 1800000000,
              },
            },
          },
        } as unknown as Summary,
        [
          pro,
          {
            ...pro,
            plan_key: "comma_pro_v1",
            package_version: "v1",
            billing_period: "month",
            amount_minor: 6_000,
          },
        ]
      ),
      (name) =>
        name === "billing.previewChange"
          ? { preview, request: "keep-1" }
          : name === "billing.change"
            ? { url: null }
            : null
    );
    // The plan is no longer offered, yet its scheduled downgrade can be cleared.
    const keep = await screen.findByRole("button", { name: "Keep current plan" });
    await waitFor(() => expect(keep).toBeEnabled());
    expect(screen.getAllByText("Comma Max").length).toBeGreaterThan(0);
    expect(screen.getByText("$2,000.00 / year · Active")).toBeVisible();
    // Only its own period is on offer to it: no switch to show.
    expect(screen.queryByRole("button", { name: "Monthly" })).not.toBeInTheDocument();
    await userEvent.click(keep);
    const keepDialog = await screen.findByRole("dialog", {
      name: "Cancel scheduled downgrade?",
    });
    expect(
      within(keepDialog).getByRole("button", { name: "Keep downgrade" })
    ).toBeEnabled();
    await userEvent.click(
      within(keepDialog).getByRole("button", { name: "Cancel downgrade" })
    );
    await waitFor(() =>
      expect(page.named("billing.change")[0]).toMatchObject({
        workspace: "workspace-1",
        plan: "cue_max_annual_v1",
        preview,
        request: "keep-1",
      })
    );
  });

  it("falls back to Switch plan? without leaking raw plan_key when plan.name matches plan_key", async () => {
    const rawPlan = {
      ...proPlan,
      plan_key: "comma_max_monthly",
      package_code: "comma_max",
      name: "comma_max_monthly",
      amount_minor: 20_000,
      grant_credits: 200_000_000,
    };
    const preview = {
      amount_minor: 8_000,
      currency: "usd",
      effect: "upgrade" as const,
      current_price_id: "price_pro",
      proration_date: 1790000000,
      period_end: 1800000000,
    };
    renderUsageBilling(
      ready(
        {
          billing_account_id: "billing-1",
          current_credits: 60_000_000,
          active_grants: [],
          active_subscription: {
            package_code: rawPlan.package_code,
            package_version: rawPlan.package_version,
            status: "active",
            source_id: "sub_raw",
            plan: rawPlan,
            source_metadata: {
              scheduled_plan: {
                package_code: valuePlan.package_code,
                package_version: valuePlan.package_version,
                effective_at: 1800000000,
              },
            },
          },
        } as unknown as Summary,
        [valuePlan]
      ),
      (name) =>
        name === "billing.previewChange" ? { preview, request: "raw-1" } : null
    );
    const keep = await screen.findByRole("button", { name: "Keep current plan" });
    await waitFor(() => expect(keep).toBeEnabled());
    await userEvent.click(keep);
    const dialog = await screen.findByRole("dialog", { name: "Switch plan?" });
    expect(within(dialog).getByRole("button", { name: "Switch plan" })).toBeEnabled();
    expect(dialog).not.toHaveTextContent("comma_max_monthly");
    const confirmRow = document.querySelector(
      '[data-setting-id="billing.plans.confirm"]'
    );
    expect(confirmRow).not.toBeNull();
    expect(confirmRow).toHaveTextContent("Switch plan?");
    expect(confirmRow).not.toHaveTextContent("comma_max_monthly");
  });

  it("shows subscription credit expiry in balance details and keeps billing status on the page", async () => {
    renderUsageBilling(
      ready(
        {
          billing_account_id: "billing-1",
          current_credits: 12_000_000,
          active_subscription: {
            package_code: "comma_value",
            package_version: "v1",
            source_id: "sub_1",
            status: "active",
            plan: valuePlan,
          },
          active_grants: [
            {
              id: "grant_cycle",
              package_code: "comma_value",
              package_version: "v1",
              remaining_credits: 12_000_000,
              valid_from: "2026-09-01T12:00:00Z",
              expires_at: "2026-10-01T12:00:00Z",
              source_type: "subscription_cycle",
              source_id: "cycle_1",
            },
          ],
        } as unknown as Summary,
        [valuePlan]
      )
    );

    expect(await screen.findByText("12,000")).toBeVisible();
    expect(screen.getByText("$20.00 / month · Active")).toBeVisible();
    await userEvent.click(screen.getByRole("button", { name: "View details" }));
    const details = within(
      await screen.findByRole("dialog", { name: "Credit balance details" })
    );
    expect(details.getByText("Subscription credits")).toBeVisible();
    expect(
      details.getByText("12,000 credits · Subscription credits expire Oct 1, 2026")
    ).toBeVisible();
  });
});

function billingSummary(
  overrides: Partial<{
    current_credits: number;
    held_credits: number | undefined;
    available_credits: number;
    non_llm_credits: number;
    non_llm_credits_expires_at: string;
    active_subscription: {
      package_code: string;
      package_version: string;
      source_id: string;
      status: "active" | "trialing" | "past_due";
    };
  }> = {}
) {
  return {
    billing_account_id: "billing-1",
    current_credits: 0,
    active_grants: [],
    ...overrides,
    ...(overrides.active_subscription
      ? {
          active_subscription: {
            ...overrides.active_subscription,
            plan: [valuePlan, proPlan].find(
              (plan) =>
                plan.package_code === overrides.active_subscription?.package_code
            ),
          },
        }
      : {}),
  };
}
