import type { CodingKeepaliveQuota } from "@comma/core/contract";
import { formatDate } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { Dialog } from "@comma/ui/components/dialog";
import { uiClock } from "@comma/ui/clock";
import { useId, useState } from "react";
import { teamExhaustionCopy } from "../../billing/billingError";

export const KEEPALIVE_DAYS_OPTIONS = [1, 7, 30] as const;
export type KeepaliveDays = (typeof KEEPALIVE_DAYS_OPTIONS)[number];

const DAY_MS = 86_400_000;
const HOURLY_RATE_USD = 0.1192;
const FULL_MONTH_CREDITS = 85_824_000;

export function estimatedCostForDays(days: KeepaliveDays): string {
  if (days === 30) return "85.82";
  return (days * 24 * HOURLY_RATE_USD).toFixed(2);
}

function selectedCostCredits(days: KeepaliveDays): number {
  if (days === 30) return FULL_MONTH_CREDITS;
  return Math.round(days * 24 * HOURLY_RATE_USD * 1_000_000);
}

type KeepaliveListener = { id: string; fn: () => void };
const listenersByWorkspace = new Map<string, Set<KeepaliveListener>>();

/** Notifies other keepalive views in `workspaceId` (excluding `sourceId`) to refresh from the server. */
export function notifyWorkspaceKeepaliveChanged(
  workspaceId: string,
  sourceId?: string
): void {
  const listeners = listenersByWorkspace.get(workspaceId);
  if (!listeners) return;
  for (const listener of listeners) {
    if (sourceId === undefined || listener.id !== sourceId) {
      listener.fn();
    }
  }
}

/** Subscribes to keepalive mutations in `workspaceId`. Returns an unsubscribe callback. */
export function subscribeWorkspaceKeepaliveChanged(
  workspaceId: string,
  id: string,
  fn: () => void
): () => void {
  let listeners = listenersByWorkspace.get(workspaceId);
  if (!listeners) {
    listeners = new Set();
    listenersByWorkspace.set(workspaceId, listeners);
  }
  const entry: KeepaliveListener = { id, fn };
  listeners.add(entry);
  return () => {
    listeners.delete(entry);
    if (listeners.size === 0) listenersByWorkspace.delete(workspaceId);
  };
}

/** Maps backend keepalive error codes to clear, actionable messages. */
export function keepaliveErrorMessage(
  messages: ReturnType<typeof useCommaMessages>,
  error: unknown,
  fallback: string,
  fallbackLimit?: number
): string {
  const err = error as { code?: string; detail?: { limit?: number } } | null;
  switch (err?.code) {
    case "keepalive_limit_reached":
      return messages.sandbox_keepalive_limit_reached({
        limit: err.detail?.limit ?? fallbackLimit ?? 0,
      });
    case "keepalive_requires_metered_billing":
      return messages.sandbox_keepalive_requires_metered_billing();
    case "sandbox_not_running":
      return messages.sandbox_keepalive_not_running();
    case "billing_unavailable":
      return (
        teamExhaustionCopy(error, messages) ??
        messages.sandbox_keepalive_billing_unavailable()
      );
    case "pool_grant_pending":
      return messages.sandbox_keepalive_pool_grant_pending();
    default:
      return fallback;
  }
}

export interface CodingKeepaliveDialogProps {
  isOpen: boolean;
  busy: boolean;
  isRenewal: boolean;
  targetTaskId?: string | null | undefined;
  currentUntil?: string | null | undefined;
  quota?: CodingKeepaliveQuota | null | undefined;
  sandboxKind?: "member_coding_sandbox" | "coding_sandbox" | null | undefined;
  memberCapCredits?: number | null | undefined;
  memberRemainingCredits?: number | null | undefined;
  onClose: () => void;
  onConfirm: (days: KeepaliveDays) => void;
}

/**
 * Shared confirmation dialog for enabling or renewing an Always-On sandbox lease (1 / 7 / 30 days).
 * Displays seat availability, estimated expiry & shortening notice, cost estimate, persistence semantics
 * by sandbox kind, and exact-credits member cap / remaining balance warnings.
 */
export function CodingKeepaliveDialog({
  isOpen,
  busy,
  isRenewal,
  targetTaskId,
  currentUntil,
  quota,
  sandboxKind,
  memberCapCredits,
  memberRemainingCredits,
  onClose,
  onConfirm,
}: CodingKeepaliveDialogProps) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const durationLabelId = useId();
  const [days, setDays] = useState<KeepaliveDays>(7);
  const [nowMs] = useState(() => uiClock.now());

  if (!isOpen) return null;

  const estimatedUntilMs = nowMs + days * DAY_MS;
  const estimatedUntilLabel = formatDate(estimatedUntilMs, locale, {
    month: "short",
    day: "numeric",
    hour: "2-digit",
    minute: "2-digit",
  });

  const currentUntilMs = currentUntil ? Date.parse(currentUntil) : Number.NaN;
  const hasCurrentUntil = !Number.isNaN(currentUntilMs);
  const currentUntilLabel = hasCurrentUntil
    ? formatDate(currentUntilMs, locale, {
        month: "short",
        day: "numeric",
        hour: "2-digit",
        minute: "2-digit",
      })
    : null;
  const willShorten = hasCurrentUntil && estimatedUntilMs < currentUntilMs;

  const showCapWarning =
    memberCapCredits != null && FULL_MONTH_CREDITS > memberCapCredits;
  const showRemainingLowWarning =
    memberRemainingCredits != null &&
    selectedCostCredits(days) > memberRemainingCredits;

  const persistenceNotice =
    sandboxKind === "member_coding_sandbox"
      ? messages.sandbox_keepalive_non_persistent_shared()
      : messages.sandbox_keepalive_non_persistent_isolated();

  return (
    <Dialog
      isOpen
      onOpenChange={(open) => {
        if (!open && !busy) onClose();
      }}
      showCloseButton
      title={
        isRenewal
          ? messages.sandbox_keepalive_dialog_renew_title()
          : messages.sandbox_keepalive_dialog_title()
      }
    >
      <div className="flex flex-col gap-md p-md" data-testid="coding-keepalive-dialog">
        <div className="flex flex-col gap-xs">
          <span className="text-xs font-medium text-secondary" id={durationLabelId}>
            {messages.sandbox_keepalive_dialog_duration()}
          </span>
          <div
            aria-labelledby={durationLabelId}
            className="flex items-center gap-xs"
            role="radiogroup"
          >
            {KEEPALIVE_DAYS_OPTIONS.map((option) => {
              const selected = days === option;
              return (
                <label
                  className={
                    selected
                      ? "cursor-pointer rounded-md border border-brand bg-brand-solid px-sm py-xs text-xs font-medium text-white has-[:focus-visible]:ring-2 has-[:focus-visible]:ring-brand"
                      : "cursor-pointer rounded-md border border-secondary bg-primary px-sm py-xs text-xs font-medium text-secondary hover:bg-secondary has-[:focus-visible]:ring-2 has-[:focus-visible]:ring-brand"
                  }
                  data-selected={selected ? "true" : "false"}
                  key={option}
                >
                  <input
                    checked={selected}
                    className="sr-only"
                    data-testid={`keepalive-days-${option}`}
                    name="keepalive-days"
                    onChange={() => setDays(option)}
                    type="radio"
                    value={option}
                  />
                  {option === 1
                    ? messages.sandbox_keepalive_days_one({ days: option })
                    : messages.sandbox_keepalive_days_other({ days: option })}
                </label>
              );
            })}
          </div>
        </div>

        <div className="flex flex-col gap-xs rounded-lg border border-secondary bg-secondary p-sm text-xs text-secondary">
          {targetTaskId ? (
            <div data-testid="keepalive-target-task">
              {messages.sandbox_keepalive_target_task({ taskId: targetTaskId })}
            </div>
          ) : null}
          {currentUntilLabel ? (
            <div data-testid="keepalive-current-until">
              {messages.sandbox_keepalive_current_until({
                date: currentUntilLabel,
              })}
            </div>
          ) : null}
          <div data-testid="keepalive-estimated-until">
            {messages.sandbox_keepalive_estimated_until({
              date: estimatedUntilLabel,
            })}
          </div>
          {quota ? (
            <div data-testid="keepalive-seats-usage">
              {messages.sandbox_keepalive_seats_usage({
                occupied: quota.occupied,
                limit: quota.limit,
              })}
            </div>
          ) : null}
          <div data-testid="keepalive-cost-estimate">
            {messages.sandbox_keepalive_cost_estimate({
              days,
              cost: estimatedCostForDays(days),
            })}
          </div>
          {memberRemainingCredits != null ? (
            <div data-testid="keepalive-member-remaining">
              {messages.sandbox_keepalive_member_remaining({
                remaining: (memberRemainingCredits / 1_000_000).toFixed(2),
              })}
            </div>
          ) : null}
          <div data-testid="keepalive-non-persistent">{persistenceNotice}</div>
        </div>

        {willShorten ? (
          <div
            className="rounded-lg border border-warning-subtle bg-warning-primary p-sm text-xs text-warning-primary"
            data-testid="keepalive-shorten-warning"
            role="alert"
          >
            {messages.sandbox_keepalive_shorten_warning({ days })}
          </div>
        ) : null}

        {showCapWarning ? (
          <div
            className="rounded-lg border border-warning-subtle bg-warning-primary p-sm text-xs text-warning-primary"
            data-testid="keepalive-member-cap-warning"
            role="alert"
          >
            {messages.sandbox_keepalive_member_cap_warning({
              cap: String(Math.round(memberCapCredits / 1_000_000)),
            })}
          </div>
        ) : null}

        {showRemainingLowWarning ? (
          <div
            className="rounded-lg border border-warning-subtle bg-warning-primary p-sm text-xs text-warning-primary"
            data-testid="keepalive-remaining-low-warning"
            role="alert"
          >
            {messages.sandbox_keepalive_remaining_low_warning({
              cost: estimatedCostForDays(days),
              remaining: (memberRemainingCredits / 1_000_000).toFixed(2),
            })}
          </div>
        ) : null}

        <div className="flex justify-end gap-xs pt-xs">
          <Button
            hierarchy="secondary-gray"
            isDisabled={busy}
            onPress={onClose}
            size="small"
          >
            {messages.sandbox_keepalive_cancel()}
          </Button>
          <Button
            data-testid="keepalive-confirm"
            hierarchy="primary"
            isDisabled={busy}
            onPress={() => onConfirm(days)}
            size="small"
          >
            {isRenewal
              ? messages.sandbox_keepalive_confirm_renew()
              : messages.sandbox_keepalive_confirm()}
          </Button>
        </div>
      </div>
    </Dialog>
  );
}
