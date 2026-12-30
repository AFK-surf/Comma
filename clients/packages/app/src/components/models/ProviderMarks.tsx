import { Button as AriaButton } from "react-aria-components";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { ModelIcon, hasModelIcon } from "@comma/ui/components/model-icons/ModelIcon";
import {
  ModelVendorIcon,
  hasModelVendorLogo,
} from "@comma/ui/components/model-icons/ModelVendorIcon";
import { ApiConnectionIcon, MacbookIcon } from "@comma/ui/components/icons";
import { Tooltip } from "@comma/ui/components/tooltip";
import type { QuotaMeter } from "@comma/core-client";

/**
 * A provider's logo, an endpoint's mark for Custom, a computer mark for a local model server, or its
 * initial where no logo exists yet. In a settings icon tile (`tile`) every mark takes the tile's one
 * ink, and the tile is the initial's box.
 */
export function ProviderMark({
  brand,
  name,
  tile = false,
}: {
  brand: string;
  name: string;
  tile?: boolean;
}) {
  if (brand === "custom") return <ApiConnectionIcon className="size-4 shrink-0" />;
  if (brand === "local-model") return <MacbookIcon className="size-4 shrink-0" />;
  if (hasModelVendorLogo(brand)) return <ModelVendorIcon tint={tile} vendor={brand} />;
  if (hasModelIcon(brand)) return <ModelIcon brand={brand} />;
  return (
    <span
      aria-hidden="true"
      className={
        tile
          ? "flex size-4 shrink-0 items-center justify-center text-xs font-medium leading-none"
          : "flex size-4 shrink-0 items-center justify-center rounded-xs bg-quaternary text-micro font-medium leading-none text-secondary"
      }
    >
      {name.charAt(0)}
    </span>
  );
}

const resetTimeFormatters = new Map<string, Intl.DateTimeFormat>();
function resetTime(locale: string) {
  let formatter = resetTimeFormatters.get(locale);
  if (!formatter) {
    formatter = new Intl.DateTimeFormat(locale, {
      month: "short",
      day: "numeric",
      hour: "2-digit",
      minute: "2-digit",
    });
    resetTimeFormatters.set(locale, formatter);
  }
  return formatter;
}

/**
 * What is left of each plan window, with its reset time on hover. More than two windows (a Claude plan's Fable week
 * beside its own two) show their figures without bars, so the row keeps room for its name.
 */
export function QuotaMeters({ meters }: { meters: readonly QuotaMeter[] }) {
  const locale = useCommaLocale();
  const m = useCommaMessages();
  const bars = meters.length <= 2;
  // Each window holds its label, bar and figure close; windows stand well apart, so 5h and Weekly read as two.
  return (
    <span
      className="flex flex-wrap items-center gap-x-xl gap-y-xs"
      data-slot="quota-meters"
    >
      {meters.map((meter) => {
        const label =
          meter.window === "5h"
            ? m.settings_providers_quota_5h()
            : meter.window === "model" && meter.model
              ? meter.model
              : m.settings_providers_quota_week();
        const left = m.settings_providers_quota_left({ percent: meter.percent });
        return (
          <Tooltip
            key={`${meter.window}:${meter.model ?? ""}`}
            content={
              meter.resetAt
                ? m.settings_providers_quota_reset({
                    window: label,
                    time: resetTime(locale).format(new Date(meter.resetAt)),
                  })
                : label
            }
            supportingText={left}
          >
            <AriaButton
              aria-label={`${label} · ${left}`}
              className="flex cursor-default items-center gap-xs rounded-sm whitespace-nowrap outline-none focus-visible:ring-2 focus-visible:ring-brand"
            >
              <span className="text-xs text-tertiary">{label}</span>
              {bars ? (
                <span className="h-1 w-10 overflow-hidden rounded-full bg-fg-senary">
                  <span
                    className={
                      "block h-full rounded-full " +
                      (meter.percent <= 10
                        ? "bg-fg-warning-secondary"
                        : "bg-brand-solid")
                    }
                    style={{ width: `${meter.percent}%` }}
                  />
                </span>
              ) : null}
              <span
                className={
                  "min-w-[4ch] text-left text-xs tabular-nums " +
                  (meter.percent <= 10 ? "text-utility-warning-700" : "text-secondary")
                }
              >
                {meter.percent}%
              </span>
            </AriaButton>
          </Tooltip>
        );
      })}
    </span>
  );
}
