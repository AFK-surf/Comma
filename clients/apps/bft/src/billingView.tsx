import { SearchSelect } from "@comma/ui/components/dropdown";
import type { BillingOverview } from "./billingApi";
import { locale, messages } from "./messages";
import { ErrorState, Skeleton } from "./states";
import type { Resource } from "./resource";
import type { ReactNode } from "react";

const t = messages.billing;
const numberLocale = locale === "zh_Hans" ? "zh-CN" : "en-US";
const dollars = new Intl.NumberFormat(numberLocale, {
  style: "currency",
  currency: "USD",
  minimumFractionDigits: 0,
  maximumFractionDigits: 6,
});
const displayCredits = new Intl.NumberFormat(numberLocale, {
  maximumFractionDigits: 3,
});

const microCreditsPerCredit = 1_000;
const microCreditsPerDollar = 1_000_000;
export const creditsPerCent = 10_000;
export const minTopupCents = 500;
export const maxTopupCents = 5_000_000;

export const usdCredits = (credits: number) =>
  dollars.format(credits / microCreditsPerDollar);

export const creditNumber = (credits: number) =>
  displayCredits.format(credits / microCreditsPerCredit);
export const creditAmount = (credits: number) => `${creditNumber(credits)} credits`;
export const creditInput = (credits: number | null) =>
  credits === null
    ? ""
    : (credits / microCreditsPerCredit).toFixed(3).replace(/\.?0+$/, "");

/** Convert a displayed credit amount to the exact integer stored by the API. */
export function parseCreditInput(value: string) {
  const text = value.trim();
  if (text === "") return null;
  const match = /^(\d+)(?:\.(\d{1,3}))?$/.exec(text);
  if (!match) return undefined;
  const units = BigInt(match[1]!) * 1_000n + BigInt((match[2] ?? "").padEnd(3, "0"));
  return units <= BigInt(Number.MAX_SAFE_INTEGER) ? Number(units) : undefined;
}

export function parseTopupCents(value: string) {
  const credits = parseCreditInput(value);
  if (typeof credits !== "number") return credits;
  return credits % creditsPerCent === 0 ? credits / creditsPerCent : undefined;
}

const cardBrands: Record<string, string> = {
  amex: "American Express",
  cartes_bancaires: "Cartes Bancaires",
  diners: "Diners Club",
  discover: "Discover",
  eftpos_au: "eftpos",
  interac: "Interac",
  jcb: "JCB",
  mastercard: "Mastercard",
  unionpay: "UnionPay",
  visa: "Visa",
};

/** `Visa •••• 4242`; the generic name when Stripe sends neither brand nor digits. */
export function cardName(card: BillingOverview["payment_method"]) {
  const brand = card.brand ? cardBrands[card.brand] : undefined;
  const digits = card.last4 ? `•••• ${card.last4}` : undefined;
  return [brand, digits].filter(Boolean).join(" ") || t.savedCard;
}

/** What a failed, skipped, or paused top-up's code means; `undefined` when unknown. */
export const reasonText = (code: string | null | undefined) =>
  code ? (t.reasons as Record<string, string | undefined>)[code] : undefined;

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
  grace: t.statusGrace,
  unlimited_metered: t.statusNotCharged,
  waived_pre_pricing: t.statusWaived,
  expired_unpriced: t.statusUnpriced,
};

const stamp = new Intl.DateTimeFormat(locale === "zh_Hans" ? "zh-Hans" : "en", {
  month: "short",
  day: "numeric",
  hour: "numeric",
  minute: "2-digit",
});

const partsText = (list: Intl.DateTimeFormatPart[]) =>
  list.map((part) => part.value).join("");

/** `Dec 3, 6:00 PM`; a narrow column wraps it between the day and the time only. */
export function BillingTime({ iso }: { iso: string }) {
  const ms = Date.parse(iso);
  if (Number.isNaN(ms)) return t.noValue;
  const parts = stamp.formatToParts(ms);
  const hour = parts.findIndex((part) => part.type === "hour");
  return (
    <time dateTime={iso}>
      <span className="bft-billing-day">
        {partsText(parts.slice(0, hour)).trimEnd()}
      </span>{" "}
      <span className="bft-billing-day">{partsText(parts.slice(hour))}</span>
    </time>
  );
}

/** A row's status; a known reason (`Card declined`) says more than `Failed`. */
export function BillingStatus({
  status,
  reason,
}: {
  status: string;
  reason?: string | null | undefined;
}) {
  const tone = ["succeeded", "sent", "charged"].includes(status)
    ? "ok"
    : status === "failed" || status === "grace"
      ? "warn"
      : undefined;
  return (
    <span className="bft-status" data-tone={tone}>
      {reasonText(reason) ?? statuses[status] ?? status}
    </span>
  );
}

type Column = string | { label: string; className: string };

/** A hairline table flush with its section; a column's class also styles its cells. */
export function BillingTable({
  columns,
  children,
  label,
}: {
  columns: Column[];
  children: ReactNode;
  label: string;
}) {
  return (
    <div className="bft-billing-table-wrap">
      <table className="bft-table bft-billing-table" aria-label={label}>
        <thead>
          <tr>
            {columns.map((column) =>
              typeof column === "string" ? (
                <th key={column} scope="col">
                  {column}
                </th>
              ) : (
                <th className={column.className} key={column.label} scope="col">
                  {column.label}
                </th>
              )
            )}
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
