// Settings › Team Workspace › Members: the member directory with search and pages, and how many of the bought seats
// are taken. An owner or admin (`view: "admin"`, `can_manage_members`) also invites and manages members; the row menu
// offers only the writes the server would take from the viewer's role (`memberActions`). An org that sells its seats
// itself also shows its seats card here (`can_manage_seats`): buy the first seats, add or remove seats, and the change
// waiting for payment, so a full org adds seats where it invites.
import {
  settingsCompactButtonClassName,
  SettingsSectionView,
  type SettingsPanelItem,
  type SettingsPanelSection,
} from "@comma/ui/components/settings-panel";
import {
  useCall,
  useTopic,
  type TeamAdminMember,
  type TeamAdminMemberPage,
} from "@comma/core-client";
import { uiClock } from "@comma/ui/clock";
import { Button } from "@comma/ui/components/Button";
import {
  ExclamationTriangleIcon,
  PlusSmallIcon,
  SearchIcon,
} from "@comma/ui/components/icons";
import { InputField } from "@comma/ui/components/input";
import type { SettingsCategoryDefinition } from "@comma/ui/components/settings";
import { toast } from "@comma/ui/components/toast";
import { useEffect, useRef, useState } from "react";
import {
  TeamCapDialog,
  TeamInviteDialog,
  TeamMemberExitDialog,
  TeamRoleDialog,
} from "./TeamMemberDialogs";
import { TeamMembersDirectory } from "./TeamMembersDirectory";
import { TeamSeatDialog } from "./TeamSeatDialog";
import {
  seatPriceLine,
  seatState,
  seatWriteError,
  settleSeatIntent,
  type SeatState,
} from "./teamSeats";
import {
  memberName,
  memberWriteError,
  pendingSync,
  type MemberAction,
} from "./teamMembers";
import {
  codeOf,
  formatCount,
  meterItem,
  openExternal,
  roleLabel,
  teamCategoryIds,
  teamStateSections,
  type Messages,
  type TeamSettingsContext,
} from "./teamSettingsPrimitives";
import { openNativePlatformExternalUrlFromUserAction } from "../../nativePlatformActions";

/** Rows on one page of the directory. */
export const memberPageSize = 20;
/** The pause in typing before a search reads the directory. */
export const memberSearchDelayMs = 250;

type Dialog =
  | { kind: "invite" }
  | { kind: "seats"; initial?: number }
  | { kind: "cap"; member: TeamAdminMember }
  | { kind: "role"; member: TeamAdminMember; role: "owner" | "admin" | "member" }
  | { kind: "pause" | "remove"; member: TeamAdminMember };

export function useTeamSettingsMembersTab(
  ctx: TeamSettingsContext,
  shown: boolean
): SettingsCategoryDefinition {
  const { m, locale } = ctx;
  const call = useCall();
  const [search, setSearch] = useState("");
  const [query, setQuery] = useState("");
  const [offset, setOffset] = useState(0);
  const [dialog, setDialog] = useState<Dialog | null>(null);
  const [seatBusy, setSeatBusy] = useState<"portal" | "resume" | null>(null);

  // Coming back from Stripe (checkout, portal, an invoice paid) reads the org again: the seats and a change under way
  // show what the webhook settled. One read per return to the window while this page shows.
  const refresh = ctx.refresh;
  const watchesSeats =
    shown && ctx.value?.overview?.permissions.capabilities.can_manage_seats === true;
  useEffect(() => {
    if (!watchesSeats || typeof window === "undefined") return undefined;
    const back = () => {
      if (document.visibilityState !== "hidden") refresh();
    };
    window.addEventListener("focus", back);
    document.addEventListener("visibilitychange", back);
    return () => {
      window.removeEventListener("focus", back);
      document.removeEventListener("visibilitychange", back);
    };
  }, [watchesSeats, refresh]);

  // One directory read per pause in typing; a new search starts on its first page.
  useEffect(() => {
    const next = search.trim();
    if (next === query) return undefined;
    return uiClock.after(memberSearchDelayMs, () => {
      setQuery(next);
      setOffset(0);
    });
  }, [search, query]);

  const { value: members } = useTopic(
    shown
      ? {
          topic: "teamAdminMembers",
          workspace: ctx.workspace,
          limit: String(memberPageSize),
          ...(offset > 0 ? { offset: String(offset) } : {}),
          ...(query ? { query } : {}),
        }
      : null
  );
  // While the next page or search reads, the last page stays on show rather than a loading row.
  const lastPage = useRef<TeamAdminMemberPage | null>(null);
  if (members?.page) lastPage.current = members.page;
  if (!shown) lastPage.current = null;
  const page =
    members?.page ?? (members?.status === "loading" ? lastPage.current : null);

  const base = {
    compact: true,
    id: teamCategoryIds.members,
    icon: "team-members" as const,
    label: m.team_settings_members(),
    keywords: ["members", "seats", "invite", "成员", "席位", "邀请"],
  };
  const state = teamStateSections(ctx, "team.members");
  const overview = ctx.value?.overview;
  if (state || !overview) return { ...base, sections: state ?? [] };

  const { seats, general, permissions, usage } = overview;
  const myRole = general.my_role;
  const admin = myRole !== "member";
  const manage = admin && permissions.capabilities.can_manage_members;
  const count = (n: number) => formatCount(locale, n);
  const sold = seatState(overview);
  // The seats members may take: the seat limit where the org sells seats itself, else those bought. An org without
  // any (a pool funded only by manual or prepaid grants) shows no "N of 0 seats".
  const seatTotal = sold?.limit ?? seats.purchased_seats;
  const seatFact =
    seatTotal === null || seatTotal <= 0
      ? null
      : m.team_settings_member_seats_fact({
          used: count(seats.occupied_seats),
          total: count(seatTotal),
        });
  // A full org invites no one until it adds seats; an older server does not say (`can_invite` absent).
  const inviteFull = permissions.capabilities.can_invite === false;
  // A change under way takes no other until it settles: every way to add seats waits for it.
  const seatChangeOpen = sold?.pending != null;
  // Adding seats opens at one more than the org has in effect, or, before any are bought, with a seat for each
  // member and the one to invite.
  const openSeats =
    sold?.manage && !seatChangeOpen
      ? () =>
          setDialog({
            kind: "seats",
            initial: sold.subscribed
              ? Math.max(sold.current, sold.occupied) + 1
              : sold.occupied + 1,
          })
      : undefined;
  const fullWithSeats = manage && inviteFull && sold?.manage === true;
  const defaultCap = usage.pool?.default_member_cap_credits ?? null;
  const consoleUrl = general.cft_dashboard_url;

  const adminView = admin && page?.view === "admin";
  const runQuick = (write: () => Promise<unknown>, done: () => void) => {
    void write().then(
      (answer) => {
        if (pendingSync(answer)) toast.info(m.team_settings_member_pending_sync());
        done();
      },
      (failure) => toast.error(memberWriteError(m, codeOf(failure)))
    );
  };
  const onAction = (member: TeamAdminMember, action: MemberAction) => {
    const name = memberName(member);
    switch (action.kind) {
      case "role":
        // Making an owner, or giving up one's own owner rank, is confirmed first; other role changes apply at once.
        if (action.role === "owner" || (member.is_self && member.role === "owner")) {
          setDialog({ kind: "role", member, role: action.role });
          return;
        }
        runQuick(
          () =>
            call("teamAdmin.updateMemberRole", {
              workspace: ctx.workspace,
              bftUserId: member.bft_user_id,
              role: action.role,
            }),
          () =>
            toast.success(
              m.team_settings_role_saved({ name, role: roleLabel(m, action.role) })
            )
        );
        return;
      case "reinvite":
        runQuick(
          () =>
            call("teamAdmin.inviteMember", {
              workspace: ctx.workspace,
              email: member.email ?? "",
            }),
          () => toast.success(m.team_settings_invited({ email: member.email ?? name }))
        );
        return;
      case "cap":
        setDialog({ kind: "cap", member });
        return;
      default:
        setDialog({ kind: action.kind, member });
    }
  };

  const searchLabel = m.team_settings_member_search_name_email();
  const content = (
    <div className="@container/members mx-auto flex w-[640px] max-w-full min-w-0 flex-col gap-xl px-xl py-3xl">
      <header className="flex flex-col gap-lg">
        <h1 className="m-0 px-xl text-xl font-medium text-primary">{base.label}</h1>
        <div className="flex min-w-0 flex-wrap items-center gap-md">
          <InputField
            aria-label={searchLabel}
            className="min-w-0 max-w-80 flex-1"
            fieldSize="sm"
            leadingIcon={<SearchIcon className="size-4" />}
            maxLength={100}
            onChange={(event) => setSearch(event.target.value)}
            placeholder={searchLabel}
            type="search"
            value={search}
          />
          {seatFact ? (
            <span className="ms-auto text-sm text-tertiary tabular-nums">
              {seatFact}
            </span>
          ) : null}
          {manage ? (
            <Button
              className={
                seatFact
                  ? settingsCompactButtonClassName
                  : `ms-auto ${settingsCompactButtonClassName}`
              }
              hierarchy="primary"
              iconLeading={<PlusSmallIcon className="size-4" />}
              isDisabled={fullWithSeats && !openSeats}
              onPress={
                fullWithSeats
                  ? () => openSeats?.()
                  : () => setDialog({ kind: "invite" })
              }
              size="medium"
            >
              {fullWithSeats ? m.team_settings_seats_add() : m.team_settings_invite()}
            </Button>
          ) : null}
        </div>
      </header>

      {admin && sold?.manage ? (
        <SettingsSectionView
          section={seatSection(ctx, sold, {
            busy: seatBusy,
            open: (initial) =>
              setDialog({
                kind: "seats",
                ...(initial !== undefined ? { initial } : {}),
              }),
            refresh: ctx.refresh,
            portal: () => {
              setSeatBusy("portal");
              void openNativePlatformExternalUrlFromUserAction(async () => {
                const session = await call("teamAdmin.seatPortal", {
                  workspace: ctx.workspace,
                });
                return session.url;
              })
                .catch((failure: unknown) =>
                  toast.error(seatWriteError(m, failure, sold.minimum))
                )
                .finally(() => setSeatBusy(null));
            },
            // The change under way, sent again under its own key: an answer that settles it settles this
            // workspace's open intent too.
            resume: (target, key) => {
              setSeatBusy("resume");
              void call("teamAdmin.changeSeats", {
                workspace: ctx.workspace,
                quantity: target,
                operationKey: key,
              })
                .then((change) => {
                  settleSeatIntent(ctx.workspace);
                  if (change.pending)
                    toast.info(m.team_settings_seats_payment_pending());
                  else
                    toast.success(
                      m.team_settings_seats_changed({ count: count(change.quantity) })
                    );
                })
                .catch((failure: unknown) => {
                  settleSeatIntent(ctx.workspace, failure);
                  toast.error(seatWriteError(m, failure, sold.minimum));
                })
                .finally(() => setSeatBusy(null));
            },
          })}
        />
      ) : null}

      {admin && seats.over_purchased_seats && !sold?.manage ? (
        <output className="flex flex-wrap items-center gap-x-sm gap-y-xs px-xl text-sm text-utility-warning-700">
          <ExclamationTriangleIcon aria-hidden className="size-4 shrink-0" />
          <span>{m.team_settings_seats_over()}</span>
          {consoleUrl ? (
            <Button
              hierarchy="link-color"
              onPress={() => openExternal(consoleUrl)}
              size="small"
            >
              {m.team_settings_open_console()}
            </Button>
          ) : null}
        </output>
      ) : null}

      <div aria-busy={members?.status === "loading"} className="min-w-0">
        {page ? (
          <TeamMembersDirectory
            adminView={adminView}
            locale={locale}
            m={m}
            managerRole={adminView && manage ? myRole : null}
            onAction={onAction}
            onPageChange={setOffset}
            page={page}
          />
        ) : members?.status === "error" ? (
          <div className="flex flex-wrap items-center gap-md px-xl py-lg text-sm text-tertiary">
            <span>{m.team_settings_member_list_failed()}</span>
            <Button
              className={settingsCompactButtonClassName}
              hierarchy="secondary-gray"
              onPress={ctx.refresh}
              size="medium"
            >
              {m.team_settings_member_list_retry()}
            </Button>
          </div>
        ) : (
          <output className="block px-xl py-lg text-sm text-tertiary">
            {m.team_settings_member_list_loading()}
          </output>
        )}
      </div>
    </div>
  );

  const sections = [
    {
      id: "team.members.list",
      title: m.team_settings_member_list(),
      items: [
        {
          id: "team.members.list.directory",
          title: m.team_settings_member_search(),
          description: searchLabel,
        },
      ],
    },
  ];

  const orgName = general.name;
  const dialogNode = !dialog ? null : dialog.kind === "invite" ? (
    <TeamInviteDialog
      ctx={ctx}
      defaultCap={defaultCap}
      onClose={() => setDialog(null)}
      orgName={orgName}
      {...(openSeats ? { onAddSeats: openSeats } : {})}
    />
  ) : dialog.kind === "seats" ? (
    sold ? (
      <TeamSeatDialog
        ctx={ctx}
        onClose={() => setDialog(null)}
        orgName={orgName}
        seats={sold}
        {...(dialog.initial !== undefined ? { initial: dialog.initial } : {})}
      />
    ) : null
  ) : dialog.kind === "cap" ? (
    <TeamCapDialog
      ctx={ctx}
      defaultCap={defaultCap}
      member={dialog.member}
      onClose={() => setDialog(null)}
    />
  ) : dialog.kind === "role" ? (
    <TeamRoleDialog
      ctx={ctx}
      member={dialog.member}
      onClose={() => setDialog(null)}
      orgName={orgName}
      role={dialog.role}
    />
  ) : (
    <TeamMemberExitDialog
      ctx={ctx}
      kind={dialog.kind}
      member={dialog.member}
      onClose={() => setDialog(null)}
      orgName={orgName}
    />
  );

  return { ...base, content, sections, ...(dialogNode ? { overlay: dialogNode } : {}) };
}

/**
 * The seats card of an org that sells its seats itself: how many are taken of the limit and what a seat costs, the
 * way to buy or change them, a change waiting for payment or renewal, and Stripe's portal for invoices.
 */
function seatSection(
  ctx: TeamSettingsContext,
  seats: SeatState,
  actions: {
    busy: "portal" | "resume" | null;
    open: (initial?: number) => void;
    portal: () => void;
    refresh: () => void;
    resume: (target: number, key: string) => void;
  }
): SettingsPanelSection {
  const { m, locale } = ctx;
  const count = (n: number) => formatCount(locale, n);
  const price = seatPriceLine(m, locale);
  const items: SettingsPanelItem[] = [];
  if (!seats.subscribed && (seats.limit ?? 0) > 0) {
    // Seats the organization was given without a seat subscription: what they are, nothing to buy or change here.
    items.push(
      meterItem(
        "team.members.seats.used",
        m.team_settings_seats_used(),
        m.team_settings_member_seats_fact({
          used: count(seats.occupied),
          total: count(seats.limit ?? 0),
        }),
        seats.occupied,
        seats.limit ?? 0,
        { limit: "seats", description: m.team_settings_seats_assigned_detail() }
      )
    );
  } else if (!seats.subscribed) {
    items.push({
      id: "team.members.seats.none",
      title: m.team_settings_seats_none_title(),
      description: `${m.team_settings_seats_none_detail()} ${price}`,
      wholeDescription: true,
      keywords: ["seats", "buy", "席位", "购买"],
      control: {
        type: "button",
        label: m.team_settings_seats_buy(),
        onPress: () => actions.open(),
      },
    });
  } else {
    const limit = seats.current;
    items.push(
      meterItem(
        "team.members.seats.used",
        m.team_settings_seats_used(),
        m.team_settings_member_seats_fact({
          used: count(seats.occupied),
          total: count(limit),
        }),
        seats.occupied,
        limit,
        {
          limit: "seats",
          description: price,
          keywords: ["seats", "add", "remove", "席位", "增加", "减少"],
          ...(seats.pending
            ? {}
            : {
                action: {
                  label: m.team_settings_seats_change(),
                  onPress: () => actions.open(),
                },
              }),
        }
      )
    );
    if (seats.pending) items.push(pendingItem(m, count, seats.pending, actions));
    items.push({
      id: "team.members.seats.billing",
      title: m.team_settings_seats_billing(),
      description: m.team_settings_seats_billing_detail(),
      control: {
        type: "button",
        label: m.team_settings_seats_manage_billing(),
        disabled: actions.busy === "portal",
        onPress: actions.portal,
      },
    });
  }
  const full = seats.limit !== null && seats.limit > 0 && seats.occupied >= seats.limit;
  const note = seats.overdue
    ? m.team_settings_seats_past_due()
    : full
      ? m.team_settings_seats_full()
      : undefined;
  return {
    id: "team.members.seats",
    title: m.team_settings_seats(),
    items,
    ...(note ? { note } : {}),
  };
}

/**
 * The change under way, not confirmed yet (the server lets it go once it settles): an increase waiting for its
 * invoice, or any other change whose answer did not land. With its key it is checked again under that key; without
 * one the org is read again.
 */
function pendingItem(
  m: Messages,
  count: (n: number) => string,
  pending: NonNullable<SeatState["pending"]>,
  actions: {
    busy: "portal" | "resume" | null;
    refresh: () => void;
    resume: (target: number, key: string) => void;
  }
): SettingsPanelItem {
  const key = pending.key;
  return {
    id: "team.members.seats.pending",
    title: pending.increase
      ? m.team_settings_seats_pending_increase({ count: count(pending.target) })
      : m.team_settings_seats_pending_decrease({ count: count(pending.target) }),
    description: pending.increase
      ? m.team_settings_seats_pending_increase_detail()
      : m.team_settings_seats_pending_change_detail(),
    status: {
      label: pending.increase
        ? m.team_settings_seats_pending_paying()
        : m.team_settings_seats_pending_unconfirmed(),
      color: "warning",
      ...(actions.busy === "resume" ? { loading: true } : {}),
    },
    control: {
      type: "button" as const,
      label: m.team_settings_seats_pending_check(),
      disabled: actions.busy === "resume",
      onPress: key ? () => actions.resume(pending.target, key) : actions.refresh,
    },
  };
}
