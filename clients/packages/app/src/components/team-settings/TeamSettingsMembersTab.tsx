// Settings › Team Workspace › Members: the member directory with search and pages, and how many of the bought seats
// are taken (the full seat accounting is on Usage). An owner or admin (`view: "admin"`, `can_manage_members`) also
// invites and manages members; the row menu offers only the writes the server would take from the viewer's role
// (`memberActions`).
import { settingsCompactButtonClassName } from "@comma/ui/components/settings-panel";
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
import {
  memberName,
  memberWriteError,
  pendingSync,
  type MemberAction,
} from "./teamMembers";
import {
  codeOf,
  formatCount,
  openExternal,
  roleLabel,
  teamCategoryIds,
  teamStateSections,
  type TeamSettingsContext,
} from "./teamSettingsPrimitives";

/** Rows on one page of the directory. */
export const memberPageSize = 20;
/** The pause in typing before a search reads the directory. */
export const memberSearchDelayMs = 250;

type Dialog =
  | { kind: "invite" }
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
  // An org without purchased seats (self-serve, or a pool funded only by
  // manual or prepaid grants) shows no "N of 0 seats".
  const seatFact =
    seats.purchased_seats === null || seats.purchased_seats <= 0
      ? null
      : m.team_settings_member_seats_fact({
          used: count(seats.occupied_seats),
          total: count(seats.purchased_seats),
        });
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
              onPress={() => setDialog({ kind: "invite" })}
              size="sm"
            >
              {m.team_settings_invite()}
            </Button>
          ) : null}
        </div>
      </header>

      {admin && seats.over_purchased_seats ? (
        <output className="flex flex-wrap items-center gap-x-sm gap-y-xs px-xl text-sm text-utility-warning-700">
          <ExclamationTriangleIcon aria-hidden className="size-4 shrink-0" />
          <span>{m.team_settings_seats_over()}</span>
          {consoleUrl ? (
            <Button
              hierarchy="link-color"
              onPress={() => openExternal(consoleUrl)}
              size="xs"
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
              size="sm"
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
    />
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
