import type { TeamAdminOverview } from "@comma/core-client";
import { Button } from "@comma/ui/components/Button";
import { BellIcon } from "@comma/ui/components/icons";
import { TeamMeterBar, openExternal, type Messages } from "./teamSettingsPrimitives";

export function TeamMembersSeats({
  admin,
  consoleUrl,
  count,
  m,
  seats,
}: {
  admin: boolean;
  consoleUrl: string | null | undefined;
  count: (value: number) => string;
  m: Messages;
  seats: TeamAdminOverview["seats"];
}) {
  const purchased = seats.purchased_seats;
  const remaining = seats.remaining_seats;
  const capped = purchased !== null && remaining !== null;
  const stats = [
    {
      label: m.team_settings_seats_used(),
      value: capped
        ? m.team_settings_seats_used_value({
            used: count(seats.occupied_seats),
            total: count(purchased),
          })
        : count(seats.occupied_seats),
    },
    ...(admin
      ? [
          capped
            ? { label: m.team_settings_seats_left(), value: count(remaining) }
            : {
                label: m.team_settings_seats_purchased(),
                value:
                  purchased === null
                    ? m.team_settings_seats_unlimited()
                    : count(purchased),
              },
          {
            label: m.team_settings_seats_directory(),
            value: count(seats.directory_member_count),
          },
          {
            label: m.team_settings_active_workspaces(),
            value: count(seats.active_bindings_count),
          },
          {
            label: m.team_settings_pending_invites(),
            value: count(seats.pending_bindings_count),
          },
        ]
      : []),
  ];

  return (
    <section
      aria-label={m.team_settings_seats()}
      className="flex min-w-0 flex-col gap-md border-b border-secondary pb-xl"
    >
      <dl className="m-0 grid grid-cols-2 gap-x-lg gap-y-md @min-[34rem]/members:grid-cols-[minmax(0,1.2fr)_repeat(4,minmax(max-content,1fr))]">
        {stats.map(({ label, value }, index) => (
          <div
            className={
              index === 0
                ? "col-span-2 min-w-0 max-w-40 @min-[34rem]/members:col-span-1"
                : "min-w-0"
            }
            key={label}
          >
            <dt className="text-xs text-tertiary">{label}</dt>
            <dd className="m-0 mt-xxs text-sm font-medium text-primary tabular-nums">
              {value}
              {index === 0 && capped ? (
                <div className="mt-xs">
                  <TeamMeterBar total={purchased} used={seats.occupied_seats} />
                </div>
              ) : null}
            </dd>
          </div>
        ))}
      </dl>
      <p className="m-0 text-xs text-tertiary">{m.team_settings_seats_rule()}</p>
      {admin && seats.over_purchased_seats ? (
        <output className="flex items-start gap-sm text-xs text-utility-warning-700">
          <span className="comma-icon-slot mt-xxs size-4 shrink-0">
            <BellIcon aria-hidden className="size-full" />
          </span>
          <span className="flex min-w-0 flex-wrap items-baseline gap-x-sm">
            <span>{m.team_settings_seats_over()}</span>
            {consoleUrl ? (
              <Button
                className="text-xs underline underline-offset-2"
                hierarchy="link-gray"
                onPress={() => openExternal(consoleUrl)}
                size="xs"
              >
                {m.team_settings_open_console()}
              </Button>
            ) : null}
          </span>
        </output>
      ) : null}
    </section>
  );
}
