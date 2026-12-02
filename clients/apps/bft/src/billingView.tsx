import { SearchSelect } from "@comma/ui/components/dropdown";
import { formatInteger } from "./format";
import { locale, messages } from "./messages";
import { ErrorState, Skeleton } from "./states";
import type { Resource } from "./resource";
import type { ReactNode } from "react";

const t = messages.billing;
const dollars = new Intl.NumberFormat(locale === "zh_Hans" ? "zh-CN" : "en-US", {
  style: "currency",
  currency: "USD",
  maximumFractionDigits: 6,
});

export const creditsPerDollar = 1_000_000;
export const creditsPerCent = 10_000;
export const minTopupCents = 500;
export const maxTopupCents = 5_000_000;

export const formatUsd = (value: number) => dollars.format(value);
export const usdCredits = (credits: number) => formatUsd(credits / creditsPerDollar);
export const usdInput = (credits: number | null) =>
  credits === null ? "" : (credits / creditsPerDollar).toFixed(6).replace(/\.?0+$/, "");

/** Parse a decimal amount without rounding it to the nearest cent or credit. */
export function parseUsd(value: string, places: 2 | 6) {
  const text = value.trim();
  if (text === "") return null;
  if (!new RegExp(`^\\d+(?:\\.\\d{1,${places}})?$`).test(text)) return undefined;
  const [whole, fraction = ""] = text.split(".");
  const units = Number(whole) * 10 ** places + Number(fraction.padEnd(places, "0"));
  return Number.isSafeInteger(units) ? units : undefined;
}

export const creditCount = (credits: number) =>
  locale === "zh_Hans"
    ? `${formatInteger(credits)} 额度`
    : `${formatInteger(credits)} credits`;

const statuses: Record<string, string> = {
  succeeded: t.statusSucceeded,
  pending: t.statusPending,
  running: t.statusProcessing,
  processing: t.statusProcessing,
  failed: t.statusFailed,
  canceled: t.statusCancelled,
  cancelled: t.statusCancelled,
  sent: t.statusSent,
  charged: t.statusCharged,
  skipped: t.statusSkipped,
};

export function BillingStatus({ status }: { status: string }) {
  const tone = ["succeeded", "sent", "charged"].includes(status)
    ? "ok"
    : status === "failed"
      ? "warn"
      : undefined;
  return (
    <span className="bft-status" data-tone={tone}>
      {statuses[status] ?? status}
    </span>
  );
}

export function BillingTable({
  columns,
  children,
  label,
}: {
  columns: string[];
  children: ReactNode;
  label: string;
}) {
  return (
    <div className="bft-billing-table-wrap">
      <table className="bft-table bft-billing-table" aria-label={label}>
        <thead>
          <tr>
            {columns.map((column) => (
              <th key={column} scope="col">
                {column}
              </th>
            ))}
          </tr>
        </thead>
        <tbody>{children}</tbody>
      </table>
    </div>
  );
}

export function BillingResource<T>({
  resource,
  retry,
  children,
}: {
  resource: Resource<T>;
  retry: () => void;
  children: (data: T) => ReactNode;
}) {
  if (resource.state === "loading") return <Skeleton height={32} />;
  if (resource.state === "error") return <ErrorState onRetry={retry} />;
  return children(resource.data);
}

type Option = { id: string; label: string; detail?: string };
const emptyOption = "__none__";

export function BillingPicker({
  label,
  value,
  onChange,
  options,
  empty = t.none,
  disabled = false,
  allowId,
  typedLabel = t.useId,
}: {
  label: string;
  value: string;
  onChange: (value: string) => void;
  options: readonly Option[];
  empty?: string;
  disabled?: boolean;
  allowId?: RegExp | undefined;
  typedLabel?: string;
}) {
  const selected = options.find((option) => option.id === value);
  return (
    <SearchSelect
      className="bft-form-field"
      label={label}
      disabled={disabled}
      display={selected?.label ?? (value || empty)}
      emptyText={t.noMatches}
      searchPlaceholder={t.findOption}
      value={value || emptyOption}
      onChange={(id) => onChange(id === emptyOption ? "" : id)}
      items={(query) => {
        const search = query.trim().toLowerCase();
        const matches = (text: string) => text.toLowerCase().includes(search);
        const typed = query.trim();
        const pasted =
          allowId?.test(typed) && !options.some((option) => option.id === typed);
        return [
          ...(!search || matches(empty) ? [{ id: emptyOption, label: empty }] : []),
          ...options.filter(
            (option) =>
              matches(option.label) ||
              matches(option.id) ||
              matches(option.detail ?? "")
          ),
          ...(pasted ? [{ id: typed, label: typedLabel, detail: typed }] : []),
        ];
      }}
    />
  );
}
