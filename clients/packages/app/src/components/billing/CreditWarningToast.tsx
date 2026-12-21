import { memo, useEffect } from "react";
import { useCommaLocale } from "@comma/i18n/react";
import type { CreditWarning } from "@comma/core/contract";
import { Button } from "@comma/ui/components/Button";
import { GaugeIcon } from "@comma/ui/components/icons";
import { openUsageBillingSettings, resolveCreditsStopCopy } from "./outOfCredits";
import { useCreditWarning } from "./useCreditWarning";

/**
 * A workspace's credit warning in chat. A personal workspace's is a toast the member can close. A Team Workspace's
 * stays above the input while the org's pool or the member's cap is spent: chat with the Router still answers, so
 * nothing else would say why Tasks are refused.
 */
export const CreditWarningToast = memo(function CreditWarningToast({
  workspaceId,
  active,
}: {
  workspaceId: string | undefined;
  active: boolean;
}) {
  const locale = useCommaLocale();
  const { warning, showToast } = useCreditWarning(workspaceId, active);
  useEffect(() => showToast(locale), [locale, showToast, warning]);
  return warning?.scope ? <TeamCreditsNotice scope={warning.scope} /> : null;
});

export function TeamCreditsNotice({
  scope,
}: {
  scope: NonNullable<CreditWarning["scope"]>;
}) {
  const locale = useCommaLocale();
  const copy = resolveCreditsStopCopy(locale, {
    isTeamWorkspace: true,
    exhaustionScope: scope,
  });
  return (
    <output className="comma-chat-credits-notice" data-testid="team-credits-notice">
      <GaugeIcon aria-hidden className="comma-chat-credits-notice-glyph" />
      <span className="comma-chat-credits-notice-text">
        <span className="comma-chat-credits-notice-title">{copy.title}</span>
        <span className="comma-chat-credits-notice-detail">{copy.detail}</span>
      </span>
      <Button
        className="h-7 shrink-0 px-lg"
        hierarchy="secondary-gray"
        onPress={() => openUsageBillingSettings("credit_warning")}
        size="medium"
      >
        {copy.actionLabel}
      </Button>
    </output>
  );
}
