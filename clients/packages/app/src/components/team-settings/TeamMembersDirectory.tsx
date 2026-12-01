import type {
  TeamAdminMember,
  TeamAdminMemberPage,
  TeamOrgRole,
} from "@comma/core-client";
import { Avatar } from "@comma/ui/components/avatar";
import { Badge } from "@comma/ui/components/Badge";
import { Button } from "@comma/ui/components/Button";
import { MoreHorizontalIcon } from "@comma/ui/components/icons";
import { SettingsControlView } from "@comma/ui/components/settings-panel";
import { cx } from "@comma/ui/components/utils";
import { useId } from "react";
import {
  bindingBadge,
  formatUsd,
  memberActions,
  memberBindingState,
  memberName,
  type MemberAction,
  type MemberBindingState,
} from "./teamMembers";
import { formatCount, roleLabel, type Messages } from "./teamSettingsPrimitives";
import "./TeamMembersDirectory.css";

export type MemberStatusFilter = "all" | MemberBindingState;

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

  const used = formatUsd(locale, usage.monthly_used_credits, true);
  const cap = usage.cap_credits;
  return (
    <>
      <div className="tabular-nums">
        {cap === null
          ? m.team_settings_member_usage_used({ used })
          : m.team_settings_member_usage_value({ used, cap: formatUsd(locale, cap) })}
      </div>
      <div className="text-xs text-tertiary">
        {cap === null
          ? m.team_settings_member_cap_unlimited()
          : usage.cap_is_custom
            ? m.team_settings_member_cap_custom()
            : m.team_settings_member_cap_default()}
      </div>
    </>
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

function MemberRow({
  adminView,
  locale,
  m,
  managerRole,
  member,
  onAction,
}: {
  adminView: boolean;
  locale: string;
  m: Messages;
  managerRole: TeamOrgRole | null;
  member: TeamAdminMember;
  onAction: (member: TeamAdminMember, action: MemberAction) => void;
}) {
  const identityId = useId();
  const name = memberName(member);
  const status = adminView ? bindingBadge(m, memberBindingState(member)) : null;
  const actions = managerRole ? memberActions(managerRole, member) : [];
  return (
    <tr className="team-members-row">
      <th
        aria-labelledby={identityId}
        className="team-members-name text-left font-normal"
        scope="row"
      >
        <div className="flex min-w-0 items-start gap-md">
          <span aria-hidden="true" className="mt-xxs inline-flex">
            <Avatar name={name} size="sm" />
          </span>
          <div className="min-w-0 wrap-anywhere" id={identityId}>
            <div className="font-medium text-primary">
              {member.is_self ? m.team_settings_member_self({ name }) : name}
            </div>
            <div className="text-xs text-tertiary">
              {member.email ?? m.team_settings_member_no_email()}
            </div>
          </div>
        </div>
      </th>
      <td className="team-members-role">
        <Badge
          className="max-w-full wrap-anywhere whitespace-normal"
          color={member.role === "member" ? "gray" : "brand"}
        >
          {roleLabel(m, member.role)}
        </Badge>
      </td>
      {status ? (
        <>
          <td className="team-members-workspace">
            <span className="team-members-compact-label">
              {m.team_settings_member_status_column()}
            </span>
            <Badge
              className="items-baseline bg-transparent p-0 text-sm leading-[var(--text-sm--line-height)] font-normal wrap-anywhere whitespace-normal text-secondary [&>span]:self-start [&>span]:mt-[0.55em]"
              color={status.color}
              dot
            >
              {status.label}
            </Badge>
          </td>
          <td className="team-members-usage text-right wrap-anywhere text-secondary">
            <span className="team-members-compact-label">
              {m.team_settings_member_usage_column()}
            </span>
            <MemberUsage locale={locale} m={m} member={member} />
          </td>
        </>
      ) : null}
      {managerRole ? (
        <td className="team-members-actions">
          {actions.length > 0 ? (
            <SettingsControlView
              control={{
                type: "menu",
                label: m.team_settings_member_actions({ name }),
                icon: <MoreHorizontalIcon className="size-4" />,
                items: actions.map((action) => ({
                  id: action.kind === "role" ? `role-${action.role}` : action.kind,
                  label: actionLabel(m, action),
                  ...(action.kind === "remove" ? { tone: "destructive" as const } : {}),
                  onPress: () => onAction(member, action),
                })),
              }}
              label={name}
            />
          ) : null}
        </td>
      ) : null}
    </tr>
  );
}

export function TeamMembersDirectory({
  adminView,
  filter,
  locale,
  m,
  managerRole,
  onAction,
  onPageChange,
  page,
}: {
  adminView: boolean;
  filter: MemberStatusFilter;
  locale: string;
  m: Messages;
  managerRole: TeamOrgRole | null;
  onAction: (member: TeamAdminMember, action: MemberAction) => void;
  onPageChange: (offset: number) => void;
  page: TeamAdminMemberPage;
}) {
  const countId = useId();
  const count = (value: number) => formatCount(locale, value);
  const filtering = adminView && filter !== "all";
  const rows = filtering
    ? page.members.filter((member) => memberBindingState(member) === filter)
    : page.members;
  const columns = 2 + (adminView ? 2 : 0) + (managerRole ? 1 : 0);
  const emptyMessage =
    page.members.length === 0
      ? page.query
        ? m.team_settings_member_search_empty({ query: page.query })
        : m.team_settings_member_empty()
      : m.team_settings_member_filter_empty();

  return (
    <div>
      <table
        aria-label={m.team_settings_member_list()}
        className={cx(
          "team-members-table w-full table-fixed border-separate border-spacing-0 text-sm",
          adminView && "team-members-table-admin",
          managerRole && "team-members-table-actions"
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
              <>
                <th className="team-members-workspace" scope="col">
                  {m.team_settings_member_workspace_column()}
                </th>
                <th className="team-members-usage text-right" scope="col">
                  {m.team_settings_member_usage_column()}
                </th>
              </>
            ) : null}
            {managerRole ? (
              <th className="team-members-actions" scope="col">
                <span className="sr-only">
                  {m.team_settings_member_actions_column()}
                </span>
              </th>
            ) : null}
          </tr>
        </thead>
        <tbody>
          <tr>
            <td
              aria-labelledby={countId}
              className="rounded-md bg-tertiary px-md py-xs text-xs text-secondary"
              colSpan={columns}
            >
              <div
                aria-live="polite"
                className="flex flex-wrap items-baseline gap-x-sm"
                id={countId}
              >
                <span className="font-medium">
                  {filtering
                    ? m.team_settings_member_filter_count()
                    : m.team_settings_member_list()}
                </span>
                <span className="text-tertiary tabular-nums">
                  {filtering
                    ? m.team_settings_seats_used_value({
                        used: count(rows.length),
                        total: count(page.members.length),
                      })
                    : count(page.total)}
                </span>
              </div>
            </td>
          </tr>
          {rows.map((member) => (
            <MemberRow
              adminView={adminView}
              key={member.bft_user_id}
              locale={locale}
              m={m}
              managerRole={managerRole}
              member={member}
              onAction={onAction}
            />
          ))}
          {rows.length === 0 ? (
            <tr>
              <td
                className="px-md py-3xl text-center wrap-anywhere text-tertiary"
                colSpan={columns}
              >
                {emptyMessage}
              </td>
            </tr>
          ) : null}
        </tbody>
      </table>
      {page.offset > 0 || page.next_offset !== null ? (
        <div className="flex flex-wrap items-center justify-between gap-md px-md pt-lg text-xs text-tertiary">
          <span className="tabular-nums">
            {m.team_settings_member_list_range({
              from: count(page.members.length > 0 ? page.offset + 1 : 0),
              to: count(page.offset + page.members.length),
              total: count(page.total),
            })}
          </span>
          <div className="flex items-center gap-sm">
            <Button
              disabled={page.offset === 0}
              hierarchy="secondary-gray"
              onPress={() => onPageChange(Math.max(0, page.offset - page.limit))}
              size="xs"
            >
              {m.team_settings_member_page_previous()}
            </Button>
            <Button
              disabled={page.next_offset === null}
              hierarchy="secondary-gray"
              onPress={() => {
                if (page.next_offset !== null) onPageChange(page.next_offset);
              }}
              size="xs"
            >
              {m.team_settings_member_page_next()}
            </Button>
          </div>
        </div>
      ) : null}
    </div>
  );
}
