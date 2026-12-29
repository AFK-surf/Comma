// Settings › Team Workspace › Members: the member table. Rows of the shown page sit under one bar per workspace status
// (an owner's or admin's view) or under one "Members" bar (the read-only directory). Columns fall away on a narrow
// window instead of the table changing shape.
import type {
  TeamAdminMember,
  TeamAdminMemberPage,
  TeamOrgRole,
} from "@comma/core-client";
import { formatDate, type CommaLocale } from "@comma/i18n";
import { Badge, type BadgeColor } from "@comma/ui/components/Badge";
import { Button } from "@comma/ui/components/Button";
import { MoreHorizontalIcon } from "@comma/ui/components/icons";
import {
  SettingsControlView,
  settingsCompactButtonClassName,
} from "@comma/ui/components/settings-panel";
import { cx } from "@comma/ui/components/utils";
import { useId } from "react";
import {
  bindingBadge,
  memberActionGroup,
  memberActions,
  memberBindingState,
  memberName,
  type MemberAction,
  type MemberBindingState,
} from "./teamMembers";
import {
  formatCredits,
  formatCount,
  roleLabel,
  type Messages,
} from "./teamSettingsPrimitives";
import { MemberAvatar } from "./MemberAvatar";
import "./TeamMembersDirectory.css";

const bindingOrder: readonly MemberBindingState[] = [
  "active",
  "pending",
  "paused",
  "none",
];

/** Usage at or past this share of the cap shows in the warning colour. */
const nearCap = 0.9;

function MemberUsage({
  locale,
  m,
  member,
}: {
  locale: string;
  m: Messages;
  member: TeamAdminMember;
}) {
  const usage = member.usage;
  if (!usage)
    return (
      <span className="text-tertiary">{m.team_settings_member_usage_empty()}</span>
    );

  const used = formatCredits(locale, usage.monthly_used_credits);
  const cap = usage.cap_credits;
  const near = cap !== null && cap > 0 && usage.monthly_used_credits >= cap * nearCap;
  return (
    <span className="inline-flex max-w-full items-center justify-end gap-sm">
      {cap !== null && usage.cap_is_custom ? (
        <Badge color="gray" size="xs" type="badge-color">
          {m.team_settings_member_cap_custom()}
        </Badge>
      ) : null}
      <span
        className={cx(
          "truncate tabular-nums",
          near ? "text-utility-warning-700" : "text-secondary"
        )}
      >
        {cap === null
          ? m.team_settings_member_usage_used({ used })
          : m.team_settings_member_usage_value({
              used,
              cap: formatCredits(locale, cap),
            })}
      </span>
    </span>
  );
}

function actionLabel(m: Messages, action: MemberAction): string {
  switch (action.kind) {
    case "role":
      return action.role === "owner"
        ? m.team_settings_member_make_owner()
        : action.role === "admin"
          ? m.team_settings_member_make_admin()
          : m.team_settings_member_make_member();
    case "cap":
      return m.team_settings_member_edit_cap();
    case "pause":
      return m.team_settings_member_pause();
    case "reinvite":
      return m.team_settings_member_reinvite();
    case "remove":
      return m.team_settings_member_remove();
  }
}

function joinedMonth(locale: CommaLocale, iso: string | null): string {
  if (!iso) return "";
  const date = new Date(iso);
  return Number.isFinite(date.getTime())
    ? formatDate(date, locale, { month: "short", year: "numeric" })
    : "";
}

function MemberRow({
  adminView,
  locale,
  m,
  managerRole,
  member,
  onAction,
}: {
  adminView: boolean;
  locale: CommaLocale;
  m: Messages;
  managerRole: TeamOrgRole | null;
  member: TeamAdminMember;
  onAction: (member: TeamAdminMember, action: MemberAction) => void;
}) {
  const identityId = useId();
  const name = memberName(member);
  const shownName = member.is_self ? m.team_settings_member_self({ name }) : name;
  const email = member.email ?? m.team_settings_member_no_email();
  const actions = managerRole ? memberActions(managerRole, member) : [];
  return (
    <tr className="team-members-row">
      <th
        aria-labelledby={identityId}
        className="team-members-name text-left font-normal"
        scope="row"
      >
        <div className="flex min-w-0 items-center gap-md">
          <span aria-hidden="true" className="inline-flex shrink-0">
            <MemberAvatar member={member} name={name} />
          </span>
          <div className="min-w-0" id={identityId}>
            <div className="truncate font-medium text-primary" title={shownName}>
              {shownName}
            </div>
            <div className="truncate text-xs text-tertiary" title={email}>
              {email}
            </div>
          </div>
        </div>
      </th>
      <td className="team-members-role">
        <Badge
          color={
            member.role === "owner"
              ? "brand"
              : member.role === "admin"
                ? "indigo"
                : "gray"
          }
          type="badge-color"
        >
          {roleLabel(m, member.role)}
        </Badge>
      </td>
      {adminView ? (
        <td
          className={cx(
            "team-members-usage text-right",
            !managerRole && "team-members-last"
          )}
        >
          <MemberUsage locale={locale} m={m} member={member} />
        </td>
      ) : (
        <td
          className={cx(
            "team-members-joined text-tertiary tabular-nums",
            !managerRole && "team-members-last"
          )}
        >
          {joinedMonth(locale, member.joined_at)}
        </td>
      )}
      {managerRole ? (
        <td className="team-members-actions team-members-last">
          {actions.length > 0 ? (
            <div className="flex items-center justify-end">
              <SettingsControlView
                control={{
                  type: "menu",
                  label: m.team_settings_member_actions({ name }),
                  icon: <MoreHorizontalIcon className="size-4" />,
                  items: actions.map((action) => ({
                    id: action.kind === "role" ? `role-${action.role}` : action.kind,
                    label: actionLabel(m, action),
                    group: memberActionGroup(action),
                    ...(action.kind === "remove"
                      ? { tone: "destructive" as const }
                      : {}),
                    onPress: () => onAction(member, action),
                  })),
                }}
                label={name}
              />
            </div>
          ) : null}
        </td>
      ) : null}
    </tr>
  );
}

function GroupBar({
  color,
  columns,
  count,
  first,
  label,
}: {
  color?: BadgeColor | undefined;
  columns: number;
  count: string;
  first: boolean;
  label: string;
}) {
  return (
    <tr>
      <td
        aria-label={`${label} ${count}`}
        className={cx("p-0", !first && "pt-lg")}
        colSpan={columns}
      >
        <div className="flex items-baseline gap-sm rounded-md bg-tertiary px-xl py-xs text-xs">
          {color ? (
            <Badge className="text-xs" color={color} type="status">
              {label}
            </Badge>
          ) : (
            <span className="text-secondary">{label}</span>
          )}
          <span className="text-tertiary tabular-nums">{count}</span>
        </div>
      </td>
    </tr>
  );
}

export function TeamMembersDirectory({
  adminView,
  locale,
  m,
  managerRole,
  onAction,
  onPageChange,
  page,
}: {
  adminView: boolean;
  locale: CommaLocale;
  m: Messages;
  managerRole: TeamOrgRole | null;
  onAction: (member: TeamAdminMember, action: MemberAction) => void;
  onPageChange: (offset: number) => void;
  page: TeamAdminMemberPage;
}) {
  const count = (value: number) => formatCount(locale, value);
  const columns = 3 + (managerRole ? 1 : 0);
  const groups = adminView
    ? bindingOrder
        .map((state) => ({
          id: state,
          label: bindingBadge(m, state).label,
          color: bindingBadge(m, state).color as BadgeColor | undefined,
          members: page.members.filter(
            (member) => memberBindingState(member) === state
          ),
        }))
        .filter((group) => group.members.length > 0)
        .map((group) => ({ ...group, count: count(group.members.length) }))
    : page.members.length > 0
      ? [
          {
            id: "members",
            color: undefined,
            label: m.team_settings_members(),
            members: page.members,
            count: count(page.total),
          },
        ]
      : [];

  return (
    <div className="min-w-0">
      <table
        aria-label={m.team_settings_member_list()}
        className={cx(
          "team-members-table w-full table-fixed border-separate border-spacing-0 text-sm",
          adminView && "team-members-table-admin"
        )}
      >
        <thead className="text-left text-xs text-tertiary">
          <tr>
            <th className="team-members-name" scope="col">
              {m.team_settings_member_name_column()}
            </th>
            <th className="team-members-role" scope="col">
              {m.team_settings_invite_role()}
            </th>
            {adminView ? (
              <th
                className={cx(
                  "team-members-usage text-right",
                  !managerRole && "team-members-last"
                )}
                scope="col"
              >
                {m.team_settings_member_usage_column()}
              </th>
            ) : (
              <th
                className={cx(
                  "team-members-joined",
                  !managerRole && "team-members-last"
                )}
                scope="col"
              >
                {m.team_settings_member_joined_column()}
              </th>
            )}
            {managerRole ? (
              <th className="team-members-actions team-members-last" scope="col">
                <span className="sr-only">
                  {m.team_settings_member_actions_column()}
                </span>
              </th>
            ) : null}
          </tr>
        </thead>
        <tbody>
          {groups.flatMap((group, index) => [
            <GroupBar
              color={group.color}
              columns={columns}
              count={group.count}
              first={index === 0}
              key={`group-${group.id}`}
              label={group.label}
            />,
            ...group.members.map((member) => (
              <MemberRow
                adminView={adminView}
                key={member.bft_user_id}
                locale={locale}
                m={m}
                managerRole={managerRole}
                member={member}
                onAction={onAction}
              />
            )),
          ])}
          {page.members.length === 0 ? (
            <tr>
              <td
                className="px-xl py-3xl text-center wrap-anywhere text-tertiary"
                colSpan={columns}
              >
                {page.query
                  ? m.team_settings_member_search_empty({ query: page.query })
                  : m.team_settings_member_empty()}
              </td>
            </tr>
          ) : null}
        </tbody>
      </table>
      {page.offset > 0 || page.next_offset !== null ? (
        <div className="flex flex-wrap items-center justify-between gap-md px-xl pt-lg text-xs text-tertiary">
          <output aria-live="polite" className="tabular-nums">
            {m.team_settings_member_list_range({
              from: count(page.members.length > 0 ? page.offset + 1 : 0),
              to: count(page.offset + page.members.length),
              total: count(page.total),
            })}
          </output>
          <div className="flex items-center gap-sm">
            <Button
              disabled={page.offset === 0}
              hierarchy="secondary-gray"
              onPress={() => onPageChange(Math.max(0, page.offset - page.limit))}
              className={settingsCompactButtonClassName}
              size="medium"
            >
              {m.team_settings_member_page_previous()}
            </Button>
            <Button
              disabled={page.next_offset === null}
              hierarchy="secondary-gray"
              onPress={() => {
                if (page.next_offset !== null) onPageChange(page.next_offset);
              }}
              className={settingsCompactButtonClassName}
              size="medium"
            >
              {m.team_settings_member_page_next()}
            </Button>
          </div>
        </div>
      ) : null}
    </div>
  );
}
