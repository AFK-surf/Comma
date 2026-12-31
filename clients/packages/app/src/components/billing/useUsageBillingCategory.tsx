import { uiClock } from "@comma/ui/clock";
import type { ReactNode } from "react";
import { getActiveCommaConfig, type CommaChannel } from "@comma/config";
import {
  useCall,
  useTopic,
  type BillingChangePreview,
  type BillingAutoTopupSettings,
  type BillingPlan,
  type BillingReturn,
} from "@comma/core-client";
import { Button } from "@comma/ui/components/Button";
import { LoadingIndicator } from "@comma/ui/components/LoadingIndicator";
import { formatDisplayCredits } from "@comma/core/billing-display";
import { formatDate } from "@comma/i18n";
import { useCommaI18n, useCommaMessages } from "@comma/i18n/react";
import { Badge } from "@comma/ui/components/Badge";
import { Dialog } from "@comma/ui/components/dialog";
import type { SettingsCategoryDefinition } from "@comma/ui/components/settings";
import type { SettingsPanelItem } from "@comma/ui/components/settings-panel";
import { useCallback, useEffect, useRef, useState } from "react";
import {
  openNativePlatformExternalUrl,
  openNativePlatformExternalUrlFromUserAction,
} from "../../nativePlatformActions";
import { BillingAutoTopupDialog } from "./BillingAutoTopupDialog";
import { billingEntry, captureCommaBilling } from "../../analytics/client";
import { useWorkspacePreference } from "../activeWorkspace";
import {
  type BillingPeriod,
  billingPeriods,
  BillingPeriodTabs,
  BillingRedeemForm,
  formatPrice,
  subscriptionActionLabel,
  subscriptionPlanDetail,
  subscriptionPrice,
  subscriptionStatusLabel,
  isLegacyMonthlyPlan,
} from "./BillingSettings";

export const TEAMS_ORIGINS: Record<CommaChannel, string> = {
  prod: "https://teams.bridge.surf",
  staging: "https://teams-staging.bridge.surf",
  dev: "http://127.0.0.1:4101",
};

/** Where Stripe sends the person back to. */
function billingReturn(): BillingReturn {
  const config = getActiveCommaConfig();
  return { apiBase: config.apiBaseUrl, environment: config.channel };
}

/**
 * The Settings › Usage & billing category, as five cards of rows: status
 * first (which plan, how many credits, how much of this cycle is left), then
 * what is for sale (subscription plans, credit packs), then the redeem code.
 *
 * The core reads the plans and the workspace's balance while the category is
 * open; the rows are what it says, and each action is one of its calls.
 */
export function useUsageBillingCategory(enabled: boolean): SettingsCategoryDefinition {
  const m = useCommaMessages();
  const { locale } = useCommaI18n();
  const zh = locale === "zh-CN";
  const call = useCall();
  const prefer = useWorkspacePreference();
  const { value: billing = { status: "loading" } } = useTopic(
    enabled && prefer !== undefined ? { topic: "billing", prefer } : null
  );
  const ready = billing.status === "ready" ? billing : undefined;
  const workspace = ready?.workspace;
  const plans = ready?.plans ?? [];
  const summary = ready?.summary;
  const [code, setCode] = useState("");
  const [pending, setPending] = useState<string>();
  // An error stays with the page whose action raised it.
  const [error, setError] = useState<{ key: string; message: string }>();
  const [notice, setNotice] = useState<string>();
  const [storedQuote, setChangeQuote] = useState<{
    workspace: string;
    plan: BillingPlan;
    preview: BillingChangePreview;
    request: string;
  }>();
  const [billingPeriod, setBillingPeriod] = useState<BillingPeriod>("month");

  const [billingDialog, setBillingDialog] = useState<{
    workspace: string;
    kind: "balance" | "packs" | "topup";
  }>();
  const [packKey, setPackKey] = useState("");
  const [autoTopup, setAutoTopup] = useState<{
    workspace: string;
    settings: BillingAutoTopupSettings;
  }>();
  const workspaceId = workspace?.id;
  const changeQuote = storedQuote?.workspace === workspaceId ? storedQuote : undefined;
  const recordAutoTopup = useCallback(
    (settings: BillingAutoTopupSettings) => {
      if (workspaceId) setAutoTopup({ workspace: workspaceId, settings });
    },
    [workspaceId]
  );

  const activeSubscription = summary?.active_subscription;
  const isActivePlan = (plan: BillingPlan) =>
    activeSubscription?.package_code === plan.package_code &&
    activeSubscription.package_version === plan.package_version;
  const activePlan = activeSubscription?.plan ?? undefined;
  const activeOnSale = !activeSubscription || plans.some(isActivePlan);
  const legacyMonthly = !activeOnSale && isLegacyMonthlyPlan(activePlan);
  const availablePeriods = billingPeriods.filter(
    (period) =>
      (activeOnSale || legacyMonthly) &&
      (!activePlan || activePlan.billing_period === period) &&
      plans.some(
        (plan) => plan.mode === "subscription" && plan.billing_period === period
      )
  );
  // A catalog with only one period shows that period, whichever pill was last
  // chosen, and no switch: there is nothing to switch to.
  const period = availablePeriods.includes(billingPeriod)
    ? billingPeriod
    : (availablePeriods[0] ?? billingPeriod);
  const subscriptionPlans = plans.filter(
    (plan) => plan.mode === "subscription" && plan.billing_period === period
  );
  const creditPacks = plans
    .filter((plan) => plan.mode === "payment")
    .toSorted((left, right) => left.amount_minor - right.amount_minor);
  const permanentPacks = creditPacks.filter(
    (plan) => plan.package_code === "comma_credits" && plan.grant_period === "permanent"
  );
  const visibleDialog =
    billingDialog?.workspace === workspace?.id ? billingDialog?.kind : undefined;
  const closeBillingDialog = () =>
    setBillingDialog((current) =>
      current?.workspace === workspaceId ? undefined : current
    );
  const showBillingDialog = (kind: "balance" | "packs" | "topup") => {
    if (workspace) setBillingDialog({ workspace: workspace.id, kind });
  };
  const loading = enabled && billing.status === "loading";
  const opening = zh ? "正在打开…" : "Opening…";

  // A return from Stripe: the core reads the balance on a backoff, as the webhook can trail the browser.
  const returns = useBillingReturn(enabled);
  useEffect(() => {
    if (returns === 0 || !workspaceId) return;
    void call("billing.returned", { workspace: workspaceId }).catch(() => undefined);
  }, [call, returns, workspaceId]);

  // Entering the page reads the plans and the balance again, as a topic start
  // does: the menu-bar item can hold this topic, which then does not start
  // (and read) as the page opens. A page that could read nothing tries again.
  const enteredRead = useRef(false);
  useEffect(() => {
    if (!enabled) {
      enteredRead.current = false;
      return;
    }
    if (enteredRead.current || prefer === undefined) return;
    enteredRead.current = true;
    captureCommaBilling("comma_billing_opened", {
      billing_entry: billingEntry(takeHashParam("from")),
    });
    void call("billing.refresh", {}).catch(() => undefined);
  }, [call, enabled, prefer]);

  // A notice followed while the page is already open does not open it again:
  // its `from` leaves the hash, so a later entry cannot report it.
  useEffect(() => {
    if (!enabled || typeof window === "undefined") return;
    const drop = () => {
      if (enteredRead.current) takeHashParam("from");
    };
    window.addEventListener("hashchange", drop);
    return () => window.removeEventListener("hashchange", drop);
  }, [enabled]);

  // The web opens the checkout in a window of its own and gets no return
  // route: its return is that window closed with the person back on this page.
  // Stripe's return page closes it; so does the person. No timer watches it.
  const checkoutWindow = useRef<Window>(undefined);

  // Coming back to the window (from Stripe, or anywhere) reads the balance
  // again, so a webhook that landed after that backoff still shows up.
  useEffect(() => {
    if (!enabled || !workspaceId || typeof window === "undefined") return;
    const refresh = () => {
      if (document.visibilityState === "hidden") return;
      if (checkoutWindow.current?.closed) {
        checkoutWindow.current = undefined;
        captureCommaBilling("comma_billing_returned");
      }
      void call("billing.refresh", { workspace: workspaceId }).catch(() => undefined);
    };
    window.addEventListener("focus", refresh);
    document.addEventListener("visibilitychange", refresh);
    return () => {
      window.removeEventListener("focus", refresh);
      document.removeEventListener("visibilitychange", refresh);
    };
  }, [call, enabled, workspaceId]);

  const loadError =
    billing.status === "unavailable"
      ? {
          key: "load",
          message: zh
            ? "账单信息暂时无法加载，请稍后重试。"
            : "Billing is temporarily unavailable. Try again shortly.",
        }
      : undefined;
  const shownError = error ?? loadError;

  const run = async (key: string, action: () => Promise<void>) => {
    setPending(key);
    setError(undefined);
    setNotice(undefined);
    try {
      await action();
    } catch (reason) {
      setError({ key, message: billingErrorMessage(reason, zh) });
    } finally {
      setPending(undefined);
    }
  };

  const startCheckout = (plan: BillingPlan) => {
    if (!workspace) return;
    const plan_key = plan.plan_key;
    captureCommaBilling("comma_checkout_requested", { plan_key });
    void run(plan_key, async () => {
      let step: "popup_blocked" | "request_failed" | "open_failed" = "popup_blocked";
      try {
        checkoutWindow.current = await openNativePlatformExternalUrlFromUserAction(
          async () => {
            step = "request_failed";
            const session = await call("billing.checkout", {
              workspace: workspace.id,
              plan: plan_key,
              return: billingReturn(),
            });
            step = "open_failed";
            return session.url;
          }
        );
        if (!checkoutWindow.current) desktopCheckoutOpened = true;
        if (plan.mode === "payment") closeBillingDialog();
      } catch (reason) {
        // The web opens its window before it asks for the checkout: a blocked
        // window fails before the request. The server reports why a request
        // failed; a checkout it created can still fail to open in the browser.
        captureCommaBilling("comma_checkout_open_failed", {
          plan_key,
          error_kind: step,
        });
        throw reason;
      }
    });
  };

  const startSubscriptionChange = (plan: BillingPlan) => {
    if (!workspace) return;
    void run(plan.plan_key, async () => {
      const quote = await call("billing.previewChange", {
        workspace: workspace.id,
        plan: plan.plan_key,
      });
      setChangeQuote({
        workspace: workspace.id,
        plan,
        preview: quote.preview,
        request: quote.request,
      });
    });
  };

  const confirmSubscriptionChange = () => {
    if (!workspace || !changeQuote) return;
    const quote = changeQuote;
    void run(quote.plan.plan_key, async () => {
      const execute = () =>
        call("billing.change", {
          workspace: workspace.id,
          plan: quote.plan.plan_key,
          preview: quote.preview,
          request: quote.request,
          return: billingReturn(),
        });
      if (quote.preview.effect === "upgrade") {
        await openNativePlatformExternalUrlFromUserAction(async () => {
          const result = await execute();
          if (!result.url) throw new Error("subscription_payment_failed");
          return result.url;
        });
      } else {
        await execute();
      }
      setChangeQuote(undefined);
    });
  };

  const openPortal = () => {
    if (!workspace) return;
    void run("portal", async () => {
      const session = await call("billing.portal", {
        workspace: workspace.id,
        return: billingReturn(),
      });
      await openNativePlatformExternalUrl(session.url);
    });
  };

  const redeem = () => {
    const normalized = code.trim();
    if (!workspace || normalized.length < 3) return;
    void run("redeem", async () => {
      await call("billing.redeem", { workspace: workspace.id, code: normalized });
      setCode("");
      setNotice(
        zh ? "兑换成功，credits 已到账。" : "Code redeemed. Your credits are ready."
      );
    });
  };

  const packKeys = new Set(creditPacks.map((plan) => plan.plan_key));
  const planKeys = new Set(
    plans.filter((plan) => plan.mode === "subscription").map((plan) => plan.plan_key)
  );
  const errorFor = (owns: (key: string) => boolean) =>
    shownError && owns(shownError.key) ? shownError.message : undefined;
  // An annual payment also creates monthly grants. Their expiry is not a renewal date.
  const subscriptionCreditExpiry = summary?.active_grants
    .filter(
      (grant) =>
        (grant.source_type === "subscription_cycle" ||
          grant.source_type === "redeem_subscription_cycle") &&
        grant.remaining_credits > 0 &&
        grant.expires_at
    )
    .map((grant) => new Date(grant.expires_at!))
    .filter((date) => Number.isFinite(date.getTime()))
    .toSorted((left, right) => left.getTime() - right.getTime())[0];
  const creditExpiry = subscriptionCreditExpiry
    ? zh
      ? `订阅 credits 到期日：${formatDate(subscriptionCreditExpiry, locale, { dateStyle: "medium" })}`
      : `Subscription credits expire ${formatDate(subscriptionCreditExpiry, locale, { dateStyle: "medium" })}`
    : undefined;

  // Your plan: one row — what you are on, and the way to Stripe for its
  // invoices and payment method.
  const planRows: SettingsPanelItem[] = [
    {
      id: "billing.plan.current",
      title: loading
        ? "—"
        : (activePlan?.name ??
          activeSubscription?.package_code ??
          (zh ? "未订阅" : "No subscription")),
      description: activeSubscription
        ? [
            activePlan ? subscriptionPrice(activePlan, locale, zh) : undefined,
            subscriptionStatusLabel(activeSubscription.status, zh),
          ]
            .filter(Boolean)
            .join(" · ")
        : zh
          ? "订阅后每月到账 credits。"
          : "Subscribe for a monthly credit allowance.",
      keywords: ["subscription", "invoice", "stripe", "cancel", "订阅", "发票", "取消"],
      ...(activeSubscription
        ? {
            control: {
              type: "button" as const,
              label: pending === "portal" ? opening : m.settings_manage(),
              disabled: loading || pending === "portal",
              onPress: openPortal,
            },
          }
        : {}),
    },
    ...(activeSubscription && !activeOnSale && !legacyMonthly && !loading
      ? [
          {
            id: "billing.plan.legacy",
            title: m.settings_billing_change_plan(),
            description: m.settings_billing_legacy_plan_note(),
            wholeDescription: true,
            keywords: ["plan", "switch", "套餐", "切换"],
          },
        ]
      : []),
    ...errorRow(
      "billing.plan.error",
      // A plan no longer sold has no list of plans: undoing its scheduled downgrade says what went wrong here.
      errorFor(
        (key) =>
          key === "load" ||
          key === "portal" ||
          (!activeOnSale && key === activePlan?.plan_key)
      )
    ),
  ];

  const nonLlmCredits = summary?.non_llm_credits ?? 0;
  const nonLlmExpiry = summary?.non_llm_credits_expires_at
    ? new Date(summary.non_llm_credits_expires_at)
    : undefined;

  const grants = summary?.active_grants ?? [];
  const cycleBalance = grants.reduce(
    (sum, grant) =>
      grant.source_type === "subscription_cycle" ||
      grant.source_type === "redeem_subscription_cycle"
        ? sum + grant.remaining_credits
        : sum,
    0
  );
  const permanentBalance = grants.reduce(
    (sum, grant) =>
      grant.package_code === "comma_credits" && !grant.expires_at
        ? sum + grant.remaining_credits
        : sum,
    0
  );
  const total = summary?.current_credits ?? 0;
  const heldCredits = summary?.held_credits ?? 0;
  const availableCredits =
    summary?.available_credits ?? Math.max(0, total - heldCredits);
  const balanceRows: SettingsPanelItem[] = [
    {
      id: "billing.credits.balance",
      title: m.settings_credits_balance(),
      layout: "stack",
      keywords: ["credits", "balance", "余额"],
      control: {
        type: "custom",
        content: (
          <div className="flex w-full flex-col gap-sm tabular-nums">
            <p className="text-display-xs font-semibold text-primary">
              {summary ? formatDisplayCredits(total, locale) : "—"}{" "}
              <span className="text-sm font-normal text-tertiary">credits</span>
            </p>
            {summary && total > 0 && (
              <div
                className="flex h-1.5 overflow-hidden rounded-full bg-secondary"
                aria-hidden="true"
              >
                <div
                  className="bg-fg-primary"
                  style={{ width: `${Math.min(100, (cycleBalance / total) * 100)}%` }}
                />
                <div
                  className="bg-fg-quaternary"
                  style={{
                    width: `${Math.min(100, (permanentBalance / total) * 100)}%`,
                  }}
                />
              </div>
            )}
          </div>
        ),
      },
    },
    {
      id: "billing.credits.details",
      title: m.settings_billing_balance_details(),
      control: {
        type: "button",
        label: m.settings_billing_view_details(),
        disabled: !summary,
        onPress: () => showBillingDialog("balance"),
      },
    },
  ];

  // Subscription plans: the period switch is the card's first row, then one
  // row per plan of that period.
  const planListRows: SettingsPanelItem[] = [
    ...(availablePeriods.length > 0
      ? [
          ...(availablePeriods.length > 1
            ? [
                {
                  id: "billing.plans.period",
                  title: zh ? "计费周期" : "Billing period",
                  layout: "stack" as const,
                  control: {
                    type: "custom" as const,
                    content: (
                      <BillingPeriodTabs
                        available={availablePeriods}
                        onChange={setBillingPeriod}
                        period={period}
                        zh={zh}
                      />
                    ),
                  },
                },
              ]
            : []),
          ...subscriptionPlans.map(
            (plan): SettingsPanelItem => ({
              id: `billing.plans.${plan.plan_key}`,
              title: plan.name,
              description: subscriptionPlanDetail(plan, locale, zh),
              keywords: ["subscription", "upgrade", "订阅", "升级"],
              control: isActivePlan(plan)
                ? {
                    type: "custom",
                    content: (
                      <Badge color="gray" size="sm">
                        {zh ? "当前套餐" : "Current plan"}
                      </Badge>
                    ),
                  }
                : {
                    type: "button",
                    label:
                      pending === plan.plan_key
                        ? opening
                        : subscriptionActionLabel(plan, activePlan, zh, legacyMonthly),
                    disabled: loading || pending === plan.plan_key,
                    onPress: () =>
                      activeSubscription
                        ? startSubscriptionChange(plan)
                        : startCheckout(plan),
                  },
            })
          ),
        ]
      : [
          emptyRow(
            "billing.plans.empty",
            zh ? "订阅套餐" : "Subscription plans",
            loading ? (
              <LoadingIndicator label={zh ? "正在加载套餐…" : "Loading plans…"} />
            ) : zh ? (
              "暂无可用订阅套餐。"
            ) : (
              "No subscription plans available."
            )
          ),
        ]),
    ...errorRow(
      "billing.plans.error",
      errorFor((key) => planKeys.has(key))
    ),
  ];

  if (changeQuote) {
    const preview = changeQuote.preview;
    const due = new Intl.NumberFormat(locale, {
      style: "currency",
      currency: preview.currency,
    }).format(preview.amount_minor / 100);
    const nextBill = formatDate(new Date(preview.period_end * 1000), locale, {
      dateStyle: "medium",
    });
    const description =
      preview.effect === "upgrade"
        ? m.settings_billing_upgrade_confirmation({ due })
        : preview.effect === "downgrade"
          ? zh
            ? `${nextBill} 下次续费时降档。当前已付期间的套餐和额度保留。`
            : `The downgrade applies at your next renewal on ${nextBill}. Your current paid plan and credits remain available.`
          : zh
            ? "取消待降档，保持当前套餐。"
            : "Cancel the scheduled downgrade and keep your current plan.";
    const isKeepCurrent = preview.effect === "keep_current";
    const resolvedPlanName = (() => {
      const candidate = changeQuote.plan.name.trim();
      if (candidate && candidate !== changeQuote.plan.plan_key) return candidate;
      const fromCatalog = plans
        .find((p) => p.plan_key === changeQuote.plan.plan_key)
        ?.name.trim();
      if (fromCatalog && fromCatalog !== changeQuote.plan.plan_key) return fromCatalog;
      return "";
    })();
    const dialogTitle = isKeepCurrent
      ? m.settings_billing_cancel_downgrade_title()
      : resolvedPlanName
        ? m.settings_billing_switch_title({ plan: resolvedPlanName })
        : m.settings_billing_confirm_change();
    // In the plan card, which every subscriber keeps: undoing a scheduled downgrade of a plan no longer sold asks
    // here too, with no list of plans on the page.
    planRows.push({
      id: "billing.plans.confirm",
      title: dialogTitle,
      control: {
        type: "custom",
        content: (
          <Dialog
            isOpen
            title={dialogTitle}
            description={description}
            isDismissable={!pending}
            onOpenChange={(open) => {
              if (!open && !pending) setChangeQuote(undefined);
            }}
            actions={[
              {
                label: isKeepCurrent
                  ? m.settings_billing_keep_downgrade()
                  : m.settings_billing_keep_current_plan(),
                hierarchy: "secondary-gray",
                disabled: !!pending,
                onPress: () => setChangeQuote(undefined),
              },
              {
                label: isKeepCurrent
                  ? m.settings_billing_cancel_downgrade_confirm()
                  : resolvedPlanName
                    ? m.settings_billing_switch_confirm({ plan: resolvedPlanName })
                    : m.settings_billing_confirm(),
                hierarchy: "primary",
                disabled: !!pending,
                onPress: confirmSubscriptionChange,
              },
            ]}
          >
            {preview.effect === "upgrade" && (
              <dl className="flex flex-col gap-sm text-sm tabular-nums">
                <div className="flex flex-wrap justify-between gap-sm">
                  <dt>{m.settings_billing_upgrade_due()}</dt>
                  <dd>{due}</dd>
                </div>
                <div className="flex flex-wrap justify-between gap-sm">
                  <dt>{m.settings_billing_upgrade_new_allowance()}</dt>
                  <dd>
                    {formatDisplayCredits(changeQuote.plan.grant_credits, locale)}{" "}
                    credits
                  </dd>
                </div>
                <div className="flex flex-wrap justify-between gap-sm">
                  <dt>{m.settings_billing_balance_subscription()}</dt>
                  <dd>{formatDisplayCredits(cycleBalance, locale)} credits</dd>
                </div>
                <div className="flex flex-wrap justify-between gap-sm">
                  <dt>{m.settings_billing_permanent_packs()}</dt>
                  <dd>{formatDisplayCredits(permanentBalance, locale)} credits</dd>
                </div>
              </dl>
            )}
          </Dialog>
        ),
      },
    });
  }
  const scheduled = activeSubscription?.source_metadata?.scheduled_plan;
  if (scheduled) {
    const target = plans.find(
      (plan) =>
        plan.package_code === scheduled.package_code &&
        plan.package_version === scheduled.package_version
    );
    planRows.push({
      id: "billing.plan.scheduled",
      title: zh ? "待降档" : "Scheduled downgrade",
      description: `${target?.name ?? scheduled.package_code} · ${formatDate(new Date(scheduled.effective_at * 1000), locale, { dateStyle: "medium" })}`,
      control: {
        type: "button",
        label: zh ? "保持当前套餐" : "Keep current plan",
        disabled: !!pending || !activePlan,
        onPress: () => {
          if (activePlan) startSubscriptionChange(activePlan);
        },
      },
    });
  }

  if (activeSubscription) {
    const cancellation = activeSubscription.source_metadata?.cancel_at_period_end;
    const ends = activeSubscription.source_metadata?.current_period_end;
    planRows.push({
      id: "billing.plan.cancel",
      title: m.settings_billing_cancel_renewal(),
      ...(cancellation
        ? {
            description:
              (zh ? "已取消续费" : "Renewal cancelled") +
              (ends
                ? ` · ${formatDate(new Date(ends * 1000), locale, { dateStyle: "medium" })}`
                : ""),
          }
        : {}),
      control: {
        type: "button",
        label: cancellation
          ? zh
            ? "已取消"
            : "Cancelled"
          : m.settings_billing_cancel_renewal(),
        disabled: !!pending || !!cancellation,
        onPress: () => {
          if (workspace)
            void run("portal", async () => {
              await call("billing.cancelRenewal", { workspace: workspace.id });
            });
        },
      },
    });
  }

  const nowUtc = new Date(uiClock.now());
  const estimatedPackEnd = new Date(
    Date.UTC(nowUtc.getUTCFullYear(), nowUtc.getUTCMonth() + 1, 0)
  )
    .toISOString()
    .slice(0, 10);
  const paidPackExpiries = [
    ...new Set(
      (summary?.active_grants ?? [])
        .filter((grant) => grant.source_type === "stripe_checkout" && grant.expires_at)
        .map((grant) => `${grant.expires_at!.slice(0, 10)} 00:00 UTC`)
    ),
  ];

  const selectedPack =
    creditPacks.find((plan) => plan.plan_key === packKey) ?? creditPacks[0];
  const settings =
    autoTopup?.workspace === workspaceId ? autoTopup?.settings : undefined;
  const packRows: SettingsPanelItem[] = [
    {
      id: "billing.packs.choose",
      title: permanentPacks.length
        ? m.settings_billing_permanent_packs()
        : m.settings_add_credits(),
      ...(permanentPacks.length
        ? { description: m.settings_billing_permanent_pack_detail() }
        : {}),
      control: {
        type: "button",
        label: m.settings_billing_view_packs(),
        disabled: !creditPacks.length,
        onPress: () => showBillingDialog("packs"),
      },
    },
    ...(permanentPacks.length
      ? [
          {
            id: "billing.topup",
            title: m.settings_billing_auto_topup(),
            ...(settings
              ? {
                  description: settings.enabled
                    ? m.settings_billing_topup_enabled()
                    : m.settings_billing_topup_disabled(),
                }
              : {}),
            control: {
              type: "button" as const,
              label: m.settings_manage(),
              onPress: () => showBillingDialog("topup"),
            },
          },
        ]
      : []),
    ...errorRow(
      "billing.packs.error",
      errorFor((key) => packKeys.has(key))
    ),
  ];

  const billingOverlay =
    visibleDialog && workspaceId ? (
      visibleDialog === "topup" ? (
        <BillingAutoTopupDialog
          key={workspaceId}
          workspace={workspaceId}
          packs={permanentPacks}
          onClose={closeBillingDialog}
          onSave={recordAutoTopup}
          onManagePayment={openPortal}
          paymentError={errorFor((key) => key === "portal")}
          paymentPending={pending === "portal"}
        />
      ) : visibleDialog === "packs" ? (
        <Dialog
          isOpen
          title={m.settings_billing_view_packs()}
          onOpenChange={(open) => {
            if (!open && !pending) closeBillingDialog();
          }}
          isDismissable={!pending}
          actions={[
            {
              label: m.settings_profile_cancel(),
              hierarchy: "secondary-gray",
              disabled: !!pending,
              onPress: closeBillingDialog,
            },
            {
              label: selectedPack
                ? m.settings_billing_pack_pay({
                    price: formatPrice(selectedPack, locale),
                  })
                : m.settings_billing_view_packs(),
              hierarchy: "primary",
              pending: !!pending,
              disabled: !selectedPack,
              onPress: () => {
                if (selectedPack) startCheckout(selectedPack);
              },
            },
          ]}
        >
          <div className="flex flex-col gap-sm tabular-nums">
            {creditPacks.map((plan) => (
              <Button
                key={plan.plan_key}
                aria-pressed={selectedPack === plan}
                hierarchy={selectedPack === plan ? "primary" : "secondary-gray"}
                disabled={!!pending}
                onPress={() => setPackKey(plan.plan_key)}
              >
                <span className="tabular-nums">
                  {formatPrice(plan, locale)} ·{" "}
                  {formatDisplayCredits(plan.grant_credits, locale)} credits
                </span>
              </Button>
            ))}
            {selectedPack && (
              <p className="text-sm text-secondary">
                {selectedPack.grant_period === "permanent"
                  ? m.settings_billing_permanent_pack_detail()
                  : m.settings_billing_pack_expiry({ date: estimatedPackEnd })}
              </p>
            )}
            {errorFor((key) => packKeys.has(key)) && (
              <p role="alert" className="text-sm text-error-primary">
                {shownError?.message}
              </p>
            )}
          </div>
        </Dialog>
      ) : (
        <Dialog
          isOpen
          title={m.settings_billing_balance_details()}
          onOpenChange={(open) => {
            if (!open) closeBillingDialog();
          }}
        >
          <dl className="flex flex-col gap-sm tabular-nums">
            <div>
              <dt>{m.settings_billing_balance_subscription()}</dt>
              <dd>
                {formatDisplayCredits(cycleBalance, locale)} credits
                {creditExpiry && ` · ${creditExpiry}`}
              </dd>
            </div>
            <div>
              <dt>{m.settings_billing_permanent_packs()}</dt>
              <dd>{formatDisplayCredits(permanentBalance, locale)} credits</dd>
            </div>
            {total > cycleBalance + permanentBalance && (
              <div>
                <dt>{m.settings_billing_balance_other()}</dt>
                <dd>
                  {formatDisplayCredits(
                    total - cycleBalance - permanentBalance,
                    locale
                  )}{" "}
                  credits
                </dd>
              </div>
            )}
            {heldCredits > 0 && (
              <>
                <div>
                  <dt>{m.settings_billing_balance_held()}</dt>
                  <dd>{formatDisplayCredits(heldCredits, locale)} credits</dd>
                </div>
                <div>
                  <dt>{m.settings_billing_balance_available()}</dt>
                  <dd>{formatDisplayCredits(availableCredits, locale)} credits</dd>
                </div>
              </>
            )}
            {paidPackExpiries.length > 0 && (
              <div>
                <dt>{zh ? "已购充值包有效至" : "Purchased credits expire"}</dt>
                <dd>{paidPackExpiries.join(", ")}</dd>
              </div>
            )}
            {nonLlmCredits > 0 && (
              <div>
                <dt>{m.settings_billing_balance_cloud()}</dt>
                <dd>
                  {formatDisplayCredits(nonLlmCredits, locale)} credits
                  {nonLlmExpiry &&
                    ` · ${formatDate(nonLlmExpiry, locale, { dateStyle: "medium" })}`}
                </dd>
              </div>
            )}
          </dl>
        </Dialog>
      )
    ) : null;

  if (summary?.managed_by_org) {
    const teamPool = summary.team_pool;
    const orgName =
      teamPool?.org_name ??
      summary.org_name ??
      workspace?.name ??
      m.billing_team_org_fallback();
    const formatUsd = (credits: number) =>
      new Intl.NumberFormat(locale, {
        style: "currency",
        currency: "USD",
        minimumFractionDigits: credits % 1_000_000 === 0 ? 0 : 2,
        maximumFractionDigits: 2,
      }).format(credits / 1_000_000);
    const resetDate = teamPool?.period_end ? new Date(teamPool.period_end) : undefined;
    const resetLabel =
      resetDate && Number.isFinite(resetDate.getTime())
        ? m.billing_team_resets_at({
            date: formatDate(resetDate, locale, { dateStyle: "medium" }),
          })
        : undefined;
    // The period the cap and the pool count in, from its start to when it resets.
    const periodStart = teamPool?.period_start
      ? new Date(teamPool.period_start)
      : undefined;
    const periodLabel =
      periodStart &&
      Number.isFinite(periodStart.getTime()) &&
      resetDate &&
      Number.isFinite(resetDate.getTime())
        ? m.billing_team_period({
            start: formatDate(periodStart, locale, { dateStyle: "medium" }),
            end: formatDate(resetDate, locale, { dateStyle: "medium" }),
          })
        : undefined;
    const hasMemberCap =
      typeof teamPool?.member_cap_credits === "number" &&
      teamPool.member_cap_credits > 0;
    const memberCap = teamPool?.member_cap_credits ?? 0;
    const memberUsed = teamPool?.member_used_credits ?? 0;
    const memberRemaining =
      teamPool?.member_remaining_credits ?? summary.current_credits;
    // The cap is soft: use can pass it. The bar stops at full; the words say how far past.
    const memberOver = hasMemberCap ? Math.max(0, memberUsed - memberCap) : 0;
    const memberStanding =
      memberOver > 0
        ? m.billing_team_over_cap({ amount: formatUsd(memberOver) })
        : m.billing_team_remaining({ amount: formatUsd(memberRemaining) });
    const poolPrepaid = teamPool?.pool_prepaid_credits ?? 0;
    const memberPercent = hasMemberCap
      ? Math.min(100, Math.round((memberUsed / memberCap) * 100))
      : 0;
    const hasPoolTotal =
      typeof teamPool?.pool_total_credits === "number" &&
      teamPool.pool_total_credits > 0;
    const poolTotal = teamPool?.pool_total_credits ?? 0;
    const poolUsed = teamPool?.pool_used_credits ?? 0;
    const poolRemaining = teamPool?.pool_remaining_credits ?? 0;
    const poolPercent = hasPoolTotal
      ? Math.min(100, Math.round((poolUsed / poolTotal) * 100))
      : 0;

    return {
      id: "usage-billing",
      icon: "usage-billing",
      label: m.settings_usage_billing(),
      sections: [
        {
          id: "billing.team.managed",
          title: m.settings_your_plan(),
          items: [
            {
              id: "billing.team.org",
              title: m.billing_team_managed_title({ orgName }),
              description: m.billing_team_managed_detail(),
              keywords: ["team", "organization", "managed", "组织", "公司"],
              control: {
                type: "custom",
                content: (
                  <Badge color="gray" size="sm">
                    {m.workspace_team_badge()}
                  </Badge>
                ),
              },
            },
            ...errorRow(
              "billing.plan.error",
              errorFor((key) => key === "load")
            ),
          ],
        },
        {
          id: "billing.team.member",
          title: m.billing_team_your_usage(),
          items: [
            hasMemberCap
              ? {
                  id: "billing.team.member.progress",
                  title: `${formatUsd(memberUsed)} / ${formatUsd(memberCap)}`,
                  description: memberStanding,
                  keywords: ["usage", "allowance", "cap", "limit", "用量", "限额"],
                  layout: "stack" as const,
                  control: {
                    type: "custom" as const,
                    content: (
                      <div className="flex w-full flex-col gap-2">
                        <div className="flex items-baseline justify-between gap-2">
                          <span className="shrink-0 text-sm font-medium whitespace-nowrap text-primary">
                            {`${formatUsd(memberUsed)} / ${formatUsd(memberCap)}`}
                          </span>
                          <TeamUsageFacts
                            facts={[memberStanding, periodLabel ?? resetLabel]}
                          />
                        </div>
                        <div
                          aria-hidden="true"
                          className="h-1.5 w-full overflow-hidden rounded-full bg-secondary"
                        >
                          <div
                            className={
                              memberRemaining <= 0
                                ? "h-full rounded-full bg-error-solid"
                                : "h-full rounded-full bg-brand-solid"
                            }
                            style={{ width: `${memberPercent}%` }}
                          />
                        </div>
                      </div>
                    ),
                  },
                }
              : {
                  id: "billing.team.member.progress",
                  title: m.billing_team_remaining({
                    amount: formatUsd(memberRemaining),
                  }),
                  description:
                    periodLabel ?? resetLabel ?? m.billing_team_allowance_unavailable(),
                  keywords: ["usage", "allowance", "cap", "limit", "用量", "限额"],
                },
          ],
        },
        ...(teamPool && hasPoolTotal
          ? [
              {
                id: "billing.team.pool",
                title: m.billing_team_shared_pool(),
                items: [
                  {
                    id: "billing.team.pool.progress",
                    title: `${formatUsd(poolUsed)} / ${formatUsd(poolTotal)}`,
                    description: m.billing_team_pool_remaining({
                      amount: formatUsd(poolRemaining),
                    }),
                    keywords: ["pool", "seats", "shared", "共享池", "席位"],
                    layout: "stack" as const,
                    control: {
                      type: "custom" as const,
                      content: (
                        <div className="flex w-full flex-col gap-2">
                          <div className="flex items-baseline justify-between gap-2">
                            <span className="shrink-0 text-sm font-medium whitespace-nowrap text-primary">
                              {`${formatUsd(poolUsed)} / ${formatUsd(poolTotal)}`}
                            </span>
                            <TeamUsageFacts
                              facts={[
                                // A pool funded only by manual or prepaid grants has no seats to show.
                                (teamPool.purchased_seats ?? 0) > 0
                                  ? m.billing_team_purchased_seats({
                                      count: String(teamPool.purchased_seats),
                                    })
                                  : undefined,
                                m.billing_team_pool_remaining({
                                  amount: formatUsd(poolRemaining),
                                }),
                                poolPrepaid > 0
                                  ? m.billing_team_pool_prepaid({
                                      amount: formatUsd(poolPrepaid),
                                    })
                                  : undefined,
                                resetLabel,
                              ]}
                            />
                          </div>
                          <div
                            aria-hidden="true"
                            className="h-1.5 w-full overflow-hidden rounded-full bg-secondary"
                          >
                            <div
                              className={
                                poolRemaining <= 0
                                  ? "h-full rounded-full bg-error-solid"
                                  : "h-full rounded-full bg-brand-solid"
                              }
                              style={{ width: `${poolPercent}%` }}
                            />
                          </div>
                          <p className="m-0 text-xs text-tertiary">
                            {teamPool.cft_billed_separately === false
                              ? m.billing_team_pool_shared_note()
                              : m.billing_team_pool_note()}
                          </p>
                        </div>
                      ),
                    },
                  },
                ],
              },
            ]
          : teamPool
            ? [
                {
                  // No period granted the pool anything: say so, or the page reads as if
                  // the org had nothing to do with the member's zero.
                  id: "billing.team.pool",
                  title: m.billing_team_shared_pool(),
                  items: [
                    {
                      id: "billing.team.pool.empty",
                      title: m.billing_team_pool_empty_title(),
                      description: m.billing_team_pool_empty_detail(),
                      keywords: ["pool", "seats", "shared", "共享池", "席位"],
                    },
                  ],
                },
              ]
            : []),
      ],
    };
  }

  return {
    id: "usage-billing",
    icon: "usage-billing",
    label: m.settings_usage_billing(),
    overlay: billingOverlay,
    sections: [
      { id: "billing.credits", title: "", items: balanceRows },
      { id: "billing.plan", title: m.settings_your_plan(), items: planRows },
      // A subscriber whose plan is no longer sold and has nothing to switch to keeps the plan card above (its plan,
      // status, portal and cancel) and sees no empty list of plans.
      ...(availablePeriods.length > 0 || !activeSubscription || loading
        ? [
            {
              id: "billing.plans",
              title: zh ? "订阅套餐" : "Subscription plans",
              items: planListRows,
            },
          ]
        : []),
      // No packs on sale: no packs card at all (an action of a pack card that failed still shows there).
      ...(creditPacks.length > 0 || errorFor((key) => packKeys.has(key))
        ? [{ id: "billing.packs", title: m.settings_add_credits(), items: packRows }]
        : []),
      {
        id: "billing.redeem",
        title: m.settings_redeem_credits(),
        items: [
          {
            id: "billing.redeem.code",
            title: m.settings_redeem_code(),
            description: m.settings_redeem_credits_description(),
            keywords: ["code", "coupon", "兑换码"],
            layout: "field",
            control: {
              type: "custom",
              content: (
                <BillingRedeemForm
                  code={code}
                  disabled={loading || !workspace}
                  error={errorFor((key) => key === "redeem")}
                  notice={notice}
                  onCodeChange={setCode}
                  onSubmit={redeem}
                  pending={pending === "redeem"}
                  zh={zh}
                />
              ),
            },
          },
        ],
      },
    ],
  };
}

/** A card's last row when an action in it failed: the message, nothing else. */
function errorRow(id: string, message: string | undefined): SettingsPanelItem[] {
  return message
    ? [
        {
          id,
          title: message,
          layout: "stack",
          control: {
            type: "custom",
            content: (
              <p className="m-0 text-sm text-error-primary" role="alert">
                {message}
              </p>
            ),
          },
        },
      ]
    : [];
}

function emptyRow(id: string, title: string, text: ReactNode): SettingsPanelItem {
  return {
    id,
    title,
    layout: "stack",
    control: {
      type: "custom",
      content: <output className="text-sm text-tertiary">{text}</output>,
    },
  };
}

/**
 * Counts billing returns while the category is open. Electron reports a return
 * by moving the hash to `…&billing-return=<status>`; when Settings is already
 * showing this category that is only a hashchange, so the category listens for
 * it instead of reading the hash once on open. The parameter is removed once
 * read, so the next return (even with the same status) changes the hash again.
 */
function useBillingReturn(enabled: boolean): number {
  const [count, setCount] = useState(0);
  useEffect(() => {
    if (!enabled || typeof window === "undefined") return;
    const sync = () => {
      if (consumeBillingReturn()) setCount((value) => value + 1);
    };
    sync();
    window.addEventListener("hashchange", sync);
    return () => window.removeEventListener("hashchange", sync);
  }, [enabled]);
  return count;
}

/**
 * A checkout this app opened in the browser and has not seen return. The
 * return page opens the app's URL scheme for a checkout opened on the web too,
 * so only a return to a checkout of its own is this app's funnel step. A
 * return after the app restarted is not reported; it still refreshes.
 */
let desktopCheckoutOpened = false;

/** Removes `billing-return` from the hash; true when the return should refresh. */
function consumeBillingReturn(): boolean {
  const status = takeHashParam("billing-return");
  if ((status === "success" || status === "cancel") && desktopCheckoutOpened) {
    desktopCheckoutOpened = false;
    captureCommaBilling("comma_billing_returned", { state: status });
  }
  return status === "success" || status === "portal" || status === "subscription";
}

/** Reads one parameter of the hash's query and removes it, so the next one changes the hash again. */
function takeHashParam(name: string): string | null {
  const hash = window.location.hash;
  const queryStart = hash.indexOf("?");
  if (queryStart < 0) return null;
  const params = new URLSearchParams(hash.slice(queryStart + 1));
  const value = params.get(name);
  if (value === null) return null;
  params.delete(name);
  const query = params.toString();
  window.history.replaceState(
    window.history.state,
    "",
    `${hash.slice(0, queryStart)}${query ? `?${query}` : ""}`
  );
  return value;
}

function billingErrorMessage(reason: unknown, zh: boolean) {
  const code = (reason as { code?: unknown } | null)?.code;
  const messages: Record<string, readonly [string, string]> = {
    redeem_code_not_found: [
      "兑换码不存在，请检查后重试。",
      "That redeem code wasn’t found.",
    ],
    redeem_code_expired: ["这个兑换码已过期。", "That redeem code has expired."],
    redeem_code_disabled: [
      "这个兑换码已停用。",
      "That redeem code is no longer active.",
    ],
    redeem_code_max_redemptions_reached: [
      "这个兑换码已被领完。",
      "That redeem code has reached its redemption limit.",
    ],
    redeem_code_account_limit_reached: [
      "当前账户已经兑换过这个兑换码。",
      "This account has already redeemed that code.",
    ],
    active_subscription_not_found: [
      "当前订阅状态尚未同步，请稍后再试。",
      "Your current subscription is still syncing. Try again shortly.",
    ],
    plan_not_purchasable: [
      "该套餐已停售，请选择当前在售的套餐。",
      "This plan is no longer sold. Choose a current plan.",
    ],
    subscription_change_unavailable: [
      "套餐变更暂时不可用，请稍后重试。",
      "Plan changes are temporarily unavailable. Try again shortly.",
    ],
  };
  const message =
    typeof code === "string" && Object.hasOwn(messages, code)
      ? messages[code]
      : undefined;
  if (message) return message[zh ? 0 : 1];
  return zh
    ? "操作失败，请检查后重试。"
    : "That didn’t work. Check the details and try again.";
}

/** A team allowance's facts beside its amount: each its own segment, spaced apart rather than joined by a dot. */
function TeamUsageFacts({ facts }: { facts: readonly (string | undefined)[] }) {
  return (
    <span
      className="flex flex-wrap justify-end gap-x-md gap-y-xxs text-xs text-tertiary"
      data-slot="team-usage-facts"
    >
      {facts
        .filter((fact): fact is string => Boolean(fact))
        .map((fact) => (
          <span key={fact}>{fact}</span>
        ))}
    </span>
  );
}
