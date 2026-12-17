// Settings › Team Workspace: self-serve seats as the org sells them (`BridgeForTeams.TeamWorkspaceSeats`): one
// seat is one org member, the owner included, bought by the month through Stripe. The server decides every write and
// the seat limit; these helpers only word what it said and keep one key per seat change the person asked for.
import type { TeamAdminOverview } from "@comma/core-client";
import { formatDisplayCredits } from "@comma/core/billing-display";
import { formatUsd } from "./teamMembers";
import { codeOf, type Messages } from "./teamSettingsPrimitives";

/** A seat's monthly price before tax, in US cents (the seat price's `unit_amount`, tax exclusive). */
export const seatPriceCents = 8_000;
/** The credits each paid seat adds to the org's shared pool ($1 = 1,000,000). */
export const seatCredits = 80_000_000;

/** Seat subscription statuses that run: the org changes its seats instead of buying them. */
const runningStatuses = new Set(["active", "trialing", "past_due", "unpaid", "paused"]);

export interface SeatState {
  /** The viewer may buy or change seats. */
  manage: boolean;
  /** A seat subscription runs (false: the first seats are bought through checkout). */
  subscribed: boolean;
  /** The seats paid for this period (`purchased_seats`): a count above them is charged today, up to them is not. */
  paid: number;
  /** The most members the org may have now; null when seats do not limit it. */
  limit: number | null;
  /**
   * The seat count in effect, which a change starts from: the limit (a decrease waiting for renewal narrows it at
   * once, under the seats paid), else the seats paid.
   */
  current: number;
  occupied: number;
  /** The fewest seats the org may hold: one for each member, and at least one. */
  minimum: number;
  pending: { target: number; key: string | null; increase: boolean } | null;
  overdue: boolean;
}

/** The seat facts of an org that sells its seats itself; null for an org whose seats are managed elsewhere. */
export function seatState(overview: TeamAdminOverview): SeatState | null {
  const { seats, usage, permissions } = overview;
  const manage = permissions.capabilities.can_manage_seats === true;
  const status = usage.seat_subscription_status ?? null;
  if (!manage && status === null) return null;
  const subscribed = status !== null && runningStatuses.has(status);
  const paid = seats.purchased_seats ?? 0;
  const limit = seats.seat_limit ?? null;
  const current = limit ?? paid;
  const occupied = seats.occupied_seats;
  const target = seats.pending_target ?? null;
  return {
    manage,
    subscribed,
    paid,
    limit,
    current,
    occupied,
    minimum: Math.max(1, occupied),
    pending:
      target === null
        ? null
        : {
            target,
            key: seats.pending_operation_key ?? null,
            increase: target > paid,
          },
    overdue: status === "past_due" || status === "unpaid",
  };
}

/** `quantity` seats a month, before tax. */
export function seatMonthly(locale: string, quantity: number): string {
  return formatUsd(locale, quantity * seatPriceCents * 10_000);
}

/**
 * About what Stripe charges today for `added` seats over the rest of the period (its proration), before tax; null
 * when the period is not known. Stripe's own invoice is the amount charged.
 */
export function seatProration(
  locale: string,
  added: number,
  period: { start: string | null; end: string | null } | null,
  now: number
): string | null {
  const start = period?.start ? Date.parse(period.start) : Number.NaN;
  const end = period?.end ? Date.parse(period.end) : Number.NaN;
  if (!Number.isFinite(start) || !Number.isFinite(end) || end <= start) return null;
  const share = Math.min(1, Math.max(0, (end - now) / (end - start)));
  const cents = Math.round(added * seatPriceCents * share);
  return formatUsd(locale, cents * 10_000, true);
}

/** The price line every seat card and dialog says. */
export function seatPriceLine(m: Messages, locale: string): string {
  return m.team_settings_seats_price({
    price: seatMonthly(locale, 1),
    credits: formatDisplayCredits(seatCredits, locale),
    amount: formatUsd(locale, seatCredits),
  });
}

/**
 * The seat change each workspace asked for and has no settled answer to yet: its seat count and key
 * (`operation_key`: 8–100 of `A-Za-z0-9_-`). Asking for that count again (a retry, the dialog opened again) sends the
 * same key, so the server applies it once; another count is another intent, with a new key. An answer that settles
 * it (done, or refused for good) lets it go; one whose outcome is unknown keeps it.
 */
const seatIntents = new Map<string, { target: number; key: string }>();

/** The key of a seat change to `target` in `workspace`: the open intent's when it asks the same, else a new one. */
export function seatIntentKey(workspace: string, target: number): string {
  const open = seatIntents.get(workspace);
  if (open?.target === target) return open.key;
  const key = `seats-${crypto.randomUUID()}`;
  seatIntents.set(workspace, { target, key });
  return key;
}

/** A seat change of `workspace` answered: kept only while its outcome is unknown (`failure` retryable). */
export function settleSeatIntent(workspace: string, failure?: unknown): void {
  if (failure !== undefined && seatChangeRetryable(failure)) return;
  seatIntents.delete(workspace);
}

/** Whether a refused seat change may be sent again with the same key and quantity. */
export function seatChangeRetryable(failure: unknown): boolean {
  const code = codeOf(failure);
  return (
    code === "team_seat_change_unknown" ||
    code === "team_seat_subscription_unavailable" ||
    code === "billing_unavailable" ||
    code === "network" ||
    code === "timeout"
  );
}

/** What a refused seat write says, by the server's code. */
export function seatWriteError(m: Messages, failure: unknown, minimum: number): string {
  switch (codeOf(failure)) {
    case "team_seat_limit_reached":
    case "invalid_team_seat_quantity": {
      const detail = (failure as { detail?: { occupied_seats?: unknown } }).detail;
      const occupied =
        typeof detail?.occupied_seats === "number" ? detail.occupied_seats : minimum;
      return m.team_settings_seats_error_below_members({
        count: String(Math.max(1, occupied)),
      });
    }
    case "team_seat_change_pending":
      return m.team_settings_seats_error_pending();
    case "team_seat_change_unknown":
      return m.team_settings_seats_error_unknown();
    case "subscription_already_exists":
    case "subscription_checkout_pending":
      return m.team_settings_seats_error_exists();
    case "team_seat_change_too_small":
      return m.team_settings_seats_error_too_small();
    case "team_seat_period_changed":
    case "team_seat_proration_mismatch":
      return m.team_settings_seats_error_period();
    case "team_seat_paid_cycle_required":
      return m.team_settings_seats_error_unpaid();
    case "team_seat_dispute_pending":
      return m.team_settings_seats_error_dispute();
    case "insufficient_role":
    case "forbidden":
      return m.team_settings_member_error_owner_required();
    case "team_seat_price_not_configured":
    case "team_seat_subscription_unavailable":
    case "team_seat_billing_mode_unsupported":
    case "team_seat_return_url_unavailable":
    case "billing_unavailable":
    case "stripe_not_configured":
    case "teams_managed_account":
      return m.team_settings_seats_error_unavailable();
    default:
      return m.team_settings_seats_error_failed();
  }
}
