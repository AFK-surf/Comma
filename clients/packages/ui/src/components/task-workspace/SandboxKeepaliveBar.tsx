import { formatDate, type CommaLocale } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { Button } from "../Button";
import { Indicator } from "../indicator";

export interface SandboxKeepaliveBarProps {
  /** The latest keepalive expiry (ISO 8601). */
  until: string;
  onStop: () => void;
  stopping?: boolean;
  /** Renews the keepalive lease (Team Workspace managers). */
  onRenew?: (() => void) | undefined;
  renewing?: boolean | undefined;
  renewDisabled?: boolean | undefined;
}

/** The expiry as a short month and day in the viewer's language and time zone, or null when it is no date. */
export function keepaliveDate(until: string, locale: CommaLocale): string | null {
  const at = Date.parse(until);
  return Number.isNaN(at)
    ? null
    : formatDate(at, locale, { month: "short", day: "numeric" });
}

/**
 * One line above the Tasks while the person's shared sandbox runs on a keepalive lease: it is billed until the date
 * shown. Stop releases every lease; the sandbox then stops by its usual idle rules.
 */
export function SandboxKeepaliveBar({
  until,
  onStop,
  stopping = false,
  onRenew,
  renewing = false,
  renewDisabled = false,
}: SandboxKeepaliveBarProps) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const date = keepaliveDate(until, locale);
  if (date === null) return null;
  const label = messages.sandbox_keepalive_active({ date });
  return (
    <div className="px-lg pb-md" data-slot="sandbox-keepalive-bar">
      <output
        className="flex min-h-9 items-center justify-between gap-md rounded-lg border border-secondary bg-secondary py-xs pr-xs pl-md"
        data-testid="sandbox-keepalive-bar"
      >
        <span className="flex min-w-0 items-center gap-sm">
          <Indicator className="shrink-0" color="success" size="sm" />
          <span className="min-w-0 text-sm text-secondary">{label}</span>
        </span>
        <span className="flex shrink-0 items-center gap-xs">
          {onRenew ? (
            <Button
              className="shrink-0"
              hierarchy="secondary-gray"
              isDisabled={renewing || stopping || renewDisabled}
              onPress={onRenew}
              size="small"
            >
              {messages.sandbox_keepalive_renew()}
            </Button>
          ) : null}
          <Button
            className="shrink-0"
            hierarchy="secondary-gray"
            isDisabled={stopping || renewing}
            onPress={onStop}
            size="small"
          >
            {messages.sandbox_keepalive_stop()}
          </Button>
        </span>
      </output>
    </div>
  );
}
