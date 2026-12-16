// Settings › Team Workspace › Members: the seat dialog. Without a seat subscription it opens the Stripe checkout of
// the first seats (`teamAdmin.seatCheckout`); with one it sets the seat count (`teamAdmin.changeSeats`): an increase
// is charged at once for the rest of the period, a decrease applies at renewal and narrows the seat limit at once.
// One quantity asked for is one intent: trying it again sends its key again, a new quantity takes a new key.
import { useCall } from "@comma/core-client";
import { uiClock } from "@comma/ui/clock";
import { Dialog } from "@comma/ui/components/dialog";
import { InputField } from "@comma/ui/components/input";
import { toast } from "@comma/ui/components/toast";
import { useState } from "react";
import { openNativePlatformExternalUrlFromUserAction } from "../../nativePlatformActions";
import {
  seatMonthly,
  seatPriceLine,
  seatProration,
  seatIntentKey,
  seatWriteError,
  settleSeatIntent,
  type SeatState,
} from "./teamSeats";
import {
  formatCount,
  formatDay,
  type TeamSettingsContext,
} from "./teamSettingsPrimitives";

/** The most seats the dialog takes in one go; the server takes up to 2^31-1. */
const maxSeats = 100_000;

export function TeamSeatDialog({
  ctx,
  seats,
  orgName,
  initial,
  onClose,
}: {
  ctx: TeamSettingsContext;
  seats: SeatState;
  orgName: string;
  /** The quantity the dialog opens with; the seats in effect (or the minimum) when absent. */
  initial?: number;
  onClose: () => void;
}) {
  const { m, locale } = ctx;
  const call = useCall();
  const start = Math.max(
    initial ?? (seats.subscribed ? seats.current : seats.minimum),
    1
  );
  const [text, setText] = useState(String(start));
  const [pending, setPending] = useState(false);
  const [error, setError] = useState<string>();

  const parsed = /^\d{1,6}$/.test(text.trim()) ? Number(text.trim()) : Number.NaN;
  const quantity = Number.isSafeInteger(parsed) ? parsed : null;
  const belowMembers = quantity !== null && quantity < seats.minimum;
  const valid = quantity !== null && !belowMembers && quantity <= maxSeats;
  const unchanged = seats.subscribed && quantity === seats.current;
  // A change under way takes no other until it settles (the seats card checks it under its own key).
  const blocked = seats.pending !== null;
  const count = (n: number) => formatCount(locale, n);

  const pool = ctx.value?.overview?.usage.pool ?? null;
  const period = pool ? { start: pool.period_start, end: pool.period_end } : null;
  let summary: string | null = null;
  let note: string | null = null;
  if (valid && quantity !== null) {
    const total = seatMonthly(locale, quantity);
    if (!seats.subscribed) {
      summary = m.team_settings_seats_checkout_summary({ total });
    } else if (quantity > seats.paid) {
      // Only the seats above those paid this period are charged today.
      const added = quantity - seats.paid;
      const amount = seatProration(locale, added, period, uiClock.now());
      summary = amount
        ? m.team_settings_seats_increase_summary({ count: count(added), amount, total })
        : m.team_settings_seats_increase_summary_unknown({
            count: count(added),
            total,
          });
      note = m.team_settings_seats_increase_note();
    } else if (quantity > seats.current) {
      // Back up to seats already paid this period: nothing is charged today.
      summary = m.team_settings_seats_restore_summary({ total });
      note = m.team_settings_seats_decrease_note({ count: count(quantity) });
    } else if (quantity < seats.current) {
      const removed = seats.current - quantity;
      const date = formatDay(locale, pool?.period_end ?? null);
      summary = date
        ? m.team_settings_seats_decrease_summary({ count: count(removed), date, total })
        : m.team_settings_seats_decrease_summary_unknown({
            count: count(removed),
            total,
          });
      note = m.team_settings_seats_decrease_note({ count: count(quantity) });
    }
  }

  const confirm = async () => {
    if (!valid || quantity === null || unchanged || blocked || pending) return;
    setPending(true);
    setError(undefined);
    try {
      if (!seats.subscribed) {
        await openNativePlatformExternalUrlFromUserAction(async () => {
          const session = await call("teamAdmin.seatCheckout", {
            workspace: ctx.workspace,
            quantity,
          });
          return session.url;
        });
      } else {
        const change = await call("teamAdmin.changeSeats", {
          workspace: ctx.workspace,
          quantity,
          operationKey: seatIntentKey(ctx.workspace, quantity),
        }).catch((failure: unknown) => {
          settleSeatIntent(ctx.workspace, failure);
          throw failure;
        });
        settleSeatIntent(ctx.workspace);
        if (change.pending) toast.info(m.team_settings_seats_payment_pending());
        else
          toast.success(
            m.team_settings_seats_changed({ count: count(change.quantity) })
          );
      }
      onClose();
    } catch (failure) {
      setError(seatWriteError(m, failure, seats.minimum));
    } finally {
      setPending(false);
    }
  };

  return (
    <Dialog
      actions={[
        {
          label: m.settings_profile_cancel(),
          hierarchy: "secondary-gray",
          disabled: pending,
          onPress: onClose,
        },
        {
          label: seats.subscribed
            ? m.team_settings_seats_change()
            : m.team_settings_seats_checkout_confirm(),
          hierarchy: "primary",
          disabled: pending || !valid || unchanged || blocked,
          onPress: () => void confirm(),
        },
      ]}
      description={m.team_settings_seats_dialog_description({ org: orgName })}
      isDismissable={!pending}
      isOpen
      onOpenChange={(open) => {
        if (!open && !pending) onClose();
      }}
      title={
        seats.subscribed ? m.team_settings_seats_change() : m.team_settings_seats_buy()
      }
    >
      <div className="flex flex-col gap-lg">
        <InputField
          autoComplete="off"
          // oxlint-disable-next-line jsx-a11y/no-autofocus -- opens to the field it asks for, as the Dialog's own input does
          autoFocus
          className="w-full"
          hint={m.team_settings_seats_quantity_min({ count: count(seats.minimum) })}
          inputMode="numeric"
          label={m.team_settings_seats_quantity()}
          maxLength={6}
          onChange={(event) => {
            setText(event.target.value);
            setError(undefined);
          }}
          value={text}
          {...(belowMembers
            ? {
                errorMessage: m.team_settings_seats_error_below_members({
                  count: count(seats.minimum),
                }),
              }
            : {})}
        />
        <p className="m-0 text-sm text-tertiary">{seatPriceLine(m, locale)}</p>
        {summary ? (
          <div className="flex flex-col gap-xs" data-slot="team-seat-summary">
            <p className="m-0 text-sm text-primary">{summary}</p>
            {note ? <p className="m-0 text-sm text-tertiary">{note}</p> : null}
          </div>
        ) : null}
        {blocked && !error ? (
          <output className="block text-sm text-utility-warning-700">
            {m.team_settings_seats_error_pending()}
          </output>
        ) : null}
        {error ? (
          <p className="m-0 text-sm text-error-primary" role="alert">
            {error}
          </p>
        ) : null}
      </div>
    </Dialog>
  );
}
