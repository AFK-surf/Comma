import type { useCommaMessages } from "@comma/i18n/react";
import { billingFailureReason, teamExhaustionCopy } from "../billing/billingError";

/** Why people were not added to a Task together, in words: never a server's code. */
export function addMembersFailure(
  failure: unknown,
  m: ReturnType<typeof useCommaMessages>,
  /** The Task's limit as last read, for a refusal that does not say it. */
  knownLimit: number
): string {
  const { code, detail } = (failure ?? {}) as { code?: string; detail?: unknown };
  switch (code) {
    case "members_fixed":
      return m.people_member_add_failed_fixed();
    case "task_closed":
      return m.people_member_add_failed_closed();
    case "member_limit_reached": {
      const said = (detail as { limit?: unknown } | null)?.limit;
      return m.people_member_add_failed_limit({
        limit: typeof said === "number" ? said : knownLimit,
      });
    }
    case "invite_daily_limit_reached":
      return m.people_start_failed_invite_daily_limit();
    default:
      return m.task_requests_failed();
  }
}

/** Why a Task together did not start, in words: never a server's code. */
export function startFailure(
  failure: unknown,
  m: ReturnType<typeof useCommaMessages>
): string {
  const { status, code } = (failure ?? {}) as { status?: number; code?: string };
  if (code === "invite_daily_limit_reached")
    return m.people_start_failed_invite_daily_limit();
  const billing = billingFailureReason(failure);
  if (billing) {
    switch (billing) {
      case "insufficient_credits":
        return teamExhaustionCopy(failure, m) ?? m.people_start_failed_credits();
      case "account_inactive":
        return m.people_start_failed_account_inactive();
      case "missing_account":
        return m.people_start_failed_account_missing();
      case "model_not_in_plan":
        return m.chat_billing_model_not_in_plan();
      default:
        return m.people_start_failed_billing_unavailable();
    }
  }
  if (status === 409 || code === "conflict") return m.people_start_failed_started();
  if (status === 400) return m.people_start_failed_input();
  return m.people_start_failed();
}
