// Settings › Team Workspace › Members: seat accounting against what the org bought, and the member directory with
// search and pages. An owner or admin (`view: "admin"`, `can_manage_members`) also invites and manages members; the
// row menu offers only the writes the server would take from the viewer's role (`memberActions`).
import {
  useCall,
  useTopic,
  type TeamAdminMember,
  type TeamAdminMemberPage,
} from "@comma/core-client";
import { uiClock } from "@comma/ui/clock";
import { Button } from "@comma/ui/components/Button";
import { Dropdown } from "@comma/ui/components/dropdown";
import {
  ArrowUpRightIcon,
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
import { TeamMembersDirectory, type MemberStatusFilter } from "./TeamMembersDirectory";
import { TeamMembersSeats } from "./TeamMembersSeats";
import {
  bindingBadge,
  memberName,
  memberWriteError,
  pendingSync,
  writeCode,
  type MemberAction,
  type MemberBindingState,
} from "./teamMembers";
import {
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

const bindingStates: readonly MemberBindingState[] = [
  "active",
  "pending",
  "paused",
  "none",
];

export function useTeamSettingsMembersTab(
  ctx: TeamSettingsContext,
  shown: boolean
): SettingsCategoryDefinition {
  const { m, locale } = ctx;
  const call = useCall();
  const [search, setSearch] = useState("");
  const [query, setQuery] = useState("");
  const [offset, setOffset] = useState(0);
  const [filter, setFilter] = useState<MemberStatusFilter>("all");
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
  const defaultCap = usage.pool?.default_member_cap_credits ?? null;
  const consoleUrl = general.cft_dashboard_url;

  const adminView = admin && page?.view === "admin";
  const runQuick = (write: () => Promise<unknown>, done: () => void) => {
    void write().then(
      (answer) => {
        if (pendingSync(answer)) toast.info(m.team_settings_member_pending_sync());
        done();
      },
      (failure) => toast.error(memberWriteError(m, writeCode(failure)))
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
    <div className="@container/members mx-auto flex w-[640px] max-w-full min-w-0 flex-col gap-xl px-4xl py-3xl @max-[640px]/comma-window:px-xl">
      <header className="flex flex-col gap-lg">
        <h1 className="m-0 text-xl font-medium text-primary">{base.label}</h1>
        <div className="flex min-w-0 flex-wrap items-center gap-md">
          <div className="w-full @min-[32rem]/members:w-64">
            <InputField
              aria-label={searchLabel}
              fieldSize="sm"
              leadingIcon={<SearchIcon className="size-4" />}
              maxLength={100}
              onChange={(event) => setSearch(event.target.value)}
              placeholder={searchLabel}
              type="search"
              value={search}
              wrapperClassName="[&>input::placeholder]:text-tertiary [&>span]:text-tertiary"
            />
          </div>
          {adminView ? (
            <Dropdown
              ariaLabel={m.team_settings_member_filter_label()}
              items={[
                { id: "all", label: m.team_settings_member_filter_all() },
                ...bindingStates.map((id) => ({
                  id,
                  label: bindingBadge(m, id).label,
                })),
              ]}
              onChange={(value) => {
                setFilter(bindingStates.find((binding) => binding === value) ?? "all");
              }}
              size="sm"
              value={filter}
              width="content"
            />
          ) : null}
          {manage ? (
            <Button
              className="ms-auto"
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

      <TeamMembersSeats
        admin={admin}
        consoleUrl={consoleUrl}
        count={count}
        m={m}
        seats={seats}
      />

      <div
        aria-busy={members?.status === "loading"}
        className="flex min-w-0 flex-col gap-md"
      >
        {!manage ? (
          <p className="m-0 text-xs text-tertiary">
            {m.team_settings_member_directory_hint()}
          </p>
        ) : null}
        {page ? (
          <TeamMembersDirectory
            adminView={adminView}
            filter={filter}
            locale={locale}
            m={m}
            managerRole={adminView && manage ? myRole : null}
            onAction={onAction}
            onPageChange={setOffset}
            page={page}
          />
        ) : (
          <output className="block py-xl text-center text-sm text-tertiary">
            {members?.status === "error"
              ? m.team_settings_member_list_failed()
              : m.team_settings_member_list_loading()}
          </output>
        )}
      </div>

      {consoleUrl ? (
        <footer className="flex flex-wrap items-baseline justify-between gap-x-lg gap-y-xs border-t border-secondary pt-lg text-xs text-tertiary">
          <span>{m.team_settings_console_title()}</span>
          <Button
            className="text-xs"
            hierarchy="link-gray"
            iconTrailing={<ArrowUpRightIcon className="size-3" />}
            onPress={() => openExternal(consoleUrl)}
            size="xs"
          >
            {m.team_settings_open_console()}
          </Button>
        </footer>
      ) : null}
    </div>
  );

  const sections = [
    {
      id: "team.members.seats",
      title: m.team_settings_seats(),
      items: [
        {
          id: "team.members.seats.used",
          title: m.team_settings_seats_used(),
          description: m.team_settings_seats_rule(),
        },
      ],
    },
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
    ...(consoleUrl
      ? [
          {
            id: "team.members.console",
            title: "",
            items: [
              {
                id: "team.members.console.open",
                title: m.team_settings_console_title(),
                description: admin
                  ? m.team_settings_console_description()
                  : m.team_settings_console_member_description(),
              },
            ],
          },
        ]
      : []),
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
