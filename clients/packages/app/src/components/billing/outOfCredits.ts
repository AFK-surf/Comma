import { teamExhaustion, type BillingSummary } from "@comma/core/contract";
import type { CreditExhaustionScope } from "@comma/core/chat";
import { getLocale, messages, type CommaLocale } from "@comma/i18n";
import { toast, type ToastText } from "@comma/ui/components/toast";
import type { BillingEntry } from "../../analytics/client";

export const OUT_OF_CREDITS_TOAST_ID = "out-of-credits";

export type CreditsStopContext = {
  isTeamWorkspace?: boolean | undefined;
  exhaustionScope?: CreditExhaustionScope | undefined;
};

/** Infers team exhaustion scope from a billing summary belonging to the event's workspace. */
export function inferExhaustionScopeFromSummary(
  summary?: BillingSummary | null
): CreditExhaustionScope | undefined {
  return summary ? teamExhaustion(summary) : undefined;
}

export function resolveCreditsStopCopy(
  locale: CommaLocale,
  context?: CreditsStopContext
): { title: string; detail: string; actionLabel: string } {
  const scope = context?.exhaustionScope;
  if (scope === "team_member_cap") {
    return {
      title: messages.billing_team_member_cap_title(undefined, { locale }),
      detail: messages.billing_team_member_cap_detail(undefined, { locale }),
      actionLabel: messages.chat_view_usage(undefined, { locale }),
    };
  }
  if (scope === "team_pool_exhausted" || scope === "org_spend_cap_exceeded") {
    return {
      title: messages.billing_team_pool_exhausted_title(undefined, { locale }),
      detail: messages.billing_team_pool_exhausted_detail(undefined, { locale }),
      actionLabel: messages.chat_view_usage(undefined, { locale }),
    };
  }
  if (context?.isTeamWorkspace) {
    return {
      title: messages.billing_team_out_of_credits_title(undefined, { locale }),
      detail: messages.billing_team_out_of_credits_detail(undefined, { locale }),
      actionLabel: messages.chat_view_usage(undefined, { locale }),
    };
  }
  return {
    title: messages.billing_out_of_credits_title(undefined, { locale }),
    detail: messages.billing_out_of_credits_detail(undefined, { locale }),
    actionLabel: messages.chat_add_credits(undefined, { locale }),
  };
}

/** Settings › Usage & billing, where credits are added. `from` names the notice that opened it. */
export function openUsageBillingSettings(from: BillingEntry) {
  window.location.hash = `/settings?${new URLSearchParams({ category: "usage-billing", from })}`;
}

/** Opens the Settings page that fixes a funding stop. */
export function openFundingSettings(
  category: "usage-billing" | "models",
  profile?: string
) {
  const query = new URLSearchParams({ category });
  if (category === "models" && profile) query.set("profile", profile);
  window.location.hash = `/settings?${query.toString()}`;
}

/**
 * The shared out-of-credits notice for chat and background work. Every refusal raises the
 * same id, so repeated attempts replace the toast instead of stacking it. The
 * action keeps it up until it is closed or the member leaves for billing.
 */
export function showOutOfCreditsToast(
  onClose?: () => void,
  context?: CreditsStopContext & { title?: ToastText; description?: ToastText }
) {
  const resolved = () => resolveCreditsStopCopy(getLocale(), context);
  const override =
    context?.isTeamWorkspace || context?.exhaustionScope ? undefined : context;
  return toast.error(override?.title ?? (() => resolved().title), {
    actions: [
      {
        label: () => resolved().actionLabel,
        onPress: () => {
          toast.dismiss(OUT_OF_CREDITS_TOAST_ID);
          onClose?.();
          openUsageBillingSettings("out_of_credits");
        },
      },
    ],
    description: override?.description ?? (() => resolved().detail),
    icon: "gauge",
    id: OUT_OF_CREDITS_TOAST_ID,
    testId: OUT_OF_CREDITS_TOAST_ID,
    ...(onClose ? { onClose } : {}),
  });
}
