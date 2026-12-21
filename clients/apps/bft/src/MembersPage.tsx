import { Button } from "@comma/ui/components/Button";
import { Dialog } from "@comma/ui/components/dialog";
import { Dropdown } from "@comma/ui/components/dropdown";
import { InputField } from "@comma/ui/components/input";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { useState } from "react";
import {
  BftApiError,
  type BftMember,
  type BftMembers,
  type BftOrgRole,
  type BftTeamPoolSummary,
} from "./api";
import { ConfirmDialog, DialogError, writeErrorMessage } from "./dialogs";
import { formatRelative } from "./format";
import { messages } from "./messages";
import type { Resource } from "./resource";
import { spaLinkClick } from "./router";
import { ErrorState, Skeleton } from "./states";

const t = messages.members;

const MICRO_CREDITS_PER_USD = 1_000_000;
const DEFAULT_MEMBER_CAP_CREDITS = 80_000_000;
const MAX_CAP_CREDITS = 9_000_000_000_000_000;
const UNBINDABLE_STATUSES = new Set([
  "active",
  "pending_signup",
  "pending_acceptance",
  "provisioning",
]);
const PENDING_INVITE_STATUSES = new Set(["pending_signup", "pending_acceptance"]);

export interface MemberWrites {
  invite: (invite: { email: string; role: BftOrgRole }) => Promise<BftMembers>;
  changeRole: (userId: string, role: BftOrgRole) => Promise<BftMembers>;
  remove: (userId: string) => Promise<BftMembers>;
  bindComma?: (userId: string, commaEmail: string) => Promise<BftMembers>;
  unbindComma?: (userId: string) => Promise<BftMembers>;
  resendCommaInvite?: (userId: string) => Promise<BftMembers>;
  revokeCommaInvite?: (userId: string) => Promise<BftMembers>;
  adjustCreditCap?: (
    userId: string,
    input: { cap_credits?: number; reset_to_default?: boolean }
  ) => Promise<BftMembers>;
}

type InviteAction = (member: BftMember, kind: "resendInvite" | "revokeInvite") => void;

type Pending =
  | { kind: "invite" }
  | { kind: "role"; member: BftMember; role: BftOrgRole }
  | { kind: "remove"; member: BftMember }
  | { kind: "bind"; member: BftMember }
  | { kind: "unbind"; member: BftMember }
  | { kind: "resendInvite"; member: BftMember }
  | { kind: "revokeInvite"; member: BftMember }
  | { kind: "cap"; member: BftMember };

export const memberName = (member: BftMember) =>
  member.name ?? member.email ?? member.mobile ?? t.unnamed;

function formatCreditsUsd(credits: number): string {
  const usd = credits / MICRO_CREDITS_PER_USD;
  const isWhole = credits % MICRO_CREDITS_PER_USD === 0;
  return new Intl.NumberFormat(undefined, {
    style: "currency",
    currency: "USD",
    minimumFractionDigits: isWhole ? 0 : 2,
    maximumFractionDigits: 2,
  }).format(usd);
}

function formatResetDate(iso: string | null | undefined): string | undefined {
  if (!iso) return undefined;
  const date = new Date(iso);
  if (!Number.isFinite(date.getTime())) return undefined;
  return new Intl.DateTimeFormat(undefined, { dateStyle: "medium" }).format(date);
}

/** The roles this viewer may hand out; only owners grant the owner role. */
export function grantableRoles(viewer: BftMembers["viewer"]): BftOrgRole[] {
  return viewer.can_grant_owner ? ["owner", "admin", "member"] : ["admin", "member"];
}

/**
 * Whether the viewer may change `member`'s role. Admins leave owners alone, and
 * nobody changes their own role except an owner stepping down while another
 * owner remains (the server still guards the last owner).
 */
export function canEditRole(members: BftMembers, member: BftMember) {
  const { viewer } = members;
  if (!viewer.can_manage) return false;
  if (member.role === "owner" && !viewer.can_grant_owner) return false;
  if (member.user_id !== viewer.user_id) return true;
  const owners = members.members.filter((candidate) => candidate.role === "owner");
  return viewer.role === "owner" && owners.length > 1;
}

/** Removing yourself is not offered here; admins cannot remove owners. */
export function canRemove(members: BftMembers, member: BftMember) {
  const { viewer } = members;
  return (
    viewer.can_manage &&
    member.user_id !== viewer.user_id &&
    (member.role !== "owner" || viewer.can_grant_owner)
  );
}

export function MembersPage({
  org,
  orgName,
  members,
  onRetry,
  writes,
}: {
  org: string;
  orgName: string | undefined;
  members: Resource<BftMembers>;
  onRetry: () => void;
  writes: MemberWrites;
}) {
  // Every write answers with the whole list; it replaces the first load.
  const [latest, setLatest] = useState<BftMembers>();
  const [pending, setPending] = useState<Pending | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string>();
  const [errorCode, setErrorCode] = useState<string>();
  const data = latest ?? (members.state === "ready" ? members.data : undefined);

  const open = (next: Pending) => {
    setError(undefined);
    setErrorCode(undefined);
    setPending(next);
  };
  const close = () => {
    if (busy) return;
    setPending(null);
    setError(undefined);
    setErrorCode(undefined);
  };
  const run = (write: () => Promise<BftMembers>) => {
    setBusy(true);
    setError(undefined);
    setErrorCode(undefined);
    write().then(
      (next) => {
        setLatest(next);
        setBusy(false);
        setPending(null);
      },
      (caught: unknown) => {
        setBusy(false);
        setError(writeErrorMessage(caught));
        setErrorCode(caught instanceof BftApiError ? caught.code : undefined);
      }
    );
  };

  const billingHref = `/orgs/${encodeURIComponent(org)}/settings#teams-billing`;
  const inviteBillingAction =
    data?.viewer.can_manage && errorCode === "teams_subscription_required"
      ? { href: billingHref, label: t.subscriptionRequiredAction }
      : undefined;

  const pool = data?.team_workspace_pool;
  const defaultCapCredits =
    pool?.default_member_cap_credits ?? DEFAULT_MEMBER_CAP_CREDITS;
  // Admins also see the column when the org has Team Workspaces but nothing
  // bound yet, so they can bind the first member. Members only see it once
  // the org has a pool, seats or a binding they can see.
  const showTeamWorkspaceColumns = Boolean(
    pool?.exists ||
    (pool?.purchased_seats ?? 0) > 0 ||
    data?.members.some((member) => member.team_workspace != null) ||
    (data?.viewer.can_manage && pool?.team_workspaces_enabled)
  );

  return (
    <div className="bft-page">
      <div className="bft-page-header">
        <div className="bft-page-heading">
          <h1>{t.title}</h1>
          <p>{orgName ? t.description(orgName) : <Skeleton width={220} />}</p>
        </div>
        <div className="bft-page-actions">
          {data?.viewer.can_manage ? (
            <button
              className="bft-btn bft-btn-primary"
              onClick={() => open({ kind: "invite" })}
              type="button"
            >
              {t.invite}
            </button>
          ) : null}
        </div>
      </div>
      {pool && (pool.exists || pool.purchased_seats > 0) ? (
        <TeamPoolStrip pool={pool} />
      ) : null}
      {members.state === "error" && !latest ? (
        <div className="bft-panel bft-panel-fill">
          <ErrorState onRetry={onRetry} />
        </div>
      ) : (
        <MembersTable
          canAdjustCap={Boolean(writes.adjustCreditCap)}
          canBind={Boolean(writes.bindComma)}
          canUnbind={Boolean(writes.unbindComma)}
          data={data}
          onAdjustCap={(member) => open({ kind: "cap", member })}
          onBind={(member) => open({ kind: "bind", member })}
          onChangeRole={(member, role) => open({ kind: "role", member, role })}
          onRemove={(member) => open({ kind: "remove", member })}
          onInvite={
            writes.resendCommaInvite && writes.revokeCommaInvite
              ? (member, kind) => open({ kind, member })
              : undefined
          }
          onUnbind={(member) => open({ kind: "unbind", member })}
          showTeamWorkspace={showTeamWorkspaceColumns}
        />
      )}
      {data && pending?.kind === "invite" ? (
        <InviteDialog
          billingAction={inviteBillingAction}
          busy={busy}
          error={error}
          onClose={close}
          onInvite={(invite) => run(() => writes.invite(invite))}
          onInvalid={(message) => {
            setError(message);
            setErrorCode(undefined);
          }}
          orgName={orgName ?? ""}
          roles={grantableRoles(data.viewer)}
        />
      ) : null}
      {pending?.kind === "role" ? (
        <ConfirmDialog
          busy={busy}
          confirmLabel={t.changeRoleConfirm}
          description={t.changeRoleBody(
            memberName(pending.member),
            t.roles[pending.member.role],
            t.roles[pending.role]
          )}
          error={error}
          onClose={close}
          onConfirm={() =>
            run(() => writes.changeRole(pending.member.user_id, pending.role))
          }
          title={t.changeRoleTitle}
        >
          {pending.role === "owner" ? (
            <p className="bft-dialog-note">{t.changeRoleOwnerNote}</p>
          ) : null}
        </ConfirmDialog>
      ) : null}
      {pending?.kind === "remove" ? (
        <ConfirmDialog
          busy={busy}
          confirmLabel={t.removeConfirm}
          description={t.removeBody(memberName(pending.member), orgName ?? "")}
          destructive
          error={error}
          onClose={close}
          onConfirm={() => run(() => writes.remove(pending.member.user_id))}
          title={t.removeTitle}
        />
      ) : null}
      {pending?.kind === "bind" && writes.bindComma ? (
        <BindCommaDialog
          busy={busy}
          error={error}
          member={pending.member}
          onBind={(email) =>
            run(() => writes.bindComma!(pending.member.user_id, email))
          }
          onClose={close}
          onInvalid={(message) => {
            setError(message);
            setErrorCode(undefined);
          }}
        />
      ) : null}
      {pending?.kind === "unbind" && writes.unbindComma ? (
        <ConfirmDialog
          busy={busy}
          confirmLabel={t.unbindConfirm}
          description={t.unbindBody(memberName(pending.member))}
          destructive
          error={error}
          onClose={close}
          onConfirm={() => run(() => writes.unbindComma!(pending.member.user_id))}
          title={t.unbindTitle}
        />
      ) : null}
      {pending?.kind === "resendInvite" && writes.resendCommaInvite ? (
        <ConfirmDialog
          busy={busy}
          confirmLabel={t.resendInviteConfirm}
          description={t.resendInviteBody(
            memberName(pending.member),
            pending.member.team_workspace?.comma_email ?? ""
          )}
          error={error}
          onClose={close}
          onConfirm={() => run(() => writes.resendCommaInvite!(pending.member.user_id))}
          title={t.resendInviteTitle}
        />
      ) : null}
      {pending?.kind === "revokeInvite" && writes.revokeCommaInvite ? (
        <ConfirmDialog
          busy={busy}
          confirmLabel={t.revokeInviteConfirm}
          description={t.revokeInviteBody(memberName(pending.member))}
          destructive
          error={error}
          onClose={close}
          onConfirm={() => run(() => writes.revokeCommaInvite!(pending.member.user_id))}
          title={t.revokeInviteTitle}
        />
      ) : null}
      {pending?.kind === "cap" && writes.adjustCreditCap ? (
        <AdjustCreditCapDialog
          busy={busy}
          defaultCapCredits={defaultCapCredits}
          error={error}
          member={pending.member}
          onClose={close}
          onInvalid={(message) => {
            setError(message);
            setErrorCode(undefined);
          }}
          onReset={() =>
            run(() =>
              writes.adjustCreditCap!(pending.member.user_id, {
                reset_to_default: true,
              })
            )
          }
          onSave={(capCredits) =>
            run(() =>
              writes.adjustCreditCap!(pending.member.user_id, {
                cap_credits: capCredits,
              })
            )
          }
        />
      ) : null}
    </div>
  );
}

function TeamPoolStrip({ pool }: { pool: BftTeamPoolSummary }) {
  const hasAdminTotals =
    typeof pool.granted_credits === "number" &&
    typeof pool.remaining_credits === "number";
  const total = pool.granted_credits ?? 0;
  const used = pool.used_credits ?? 0;
  const remaining = pool.remaining_credits ?? 0;
  const percent = total > 0 ? Math.min(100, Math.round((used / total) * 100)) : 0;
  const resetDate = formatResetDate(pool.period_end);
  const perSeatLabel = formatCreditsUsd(pool.credits_per_seat);
  const overSeats =
    pool.over_purchased_seats ||
    (pool.purchased_seats > 0 && pool.member_count > pool.purchased_seats);
  // Show the seat formula only when it adds up: a pool funded directly, or
  // seats plus a prepaid pack or manual grant, shows its total instead.
  const seatBased =
    pool.purchased_seats > 0 && total === pool.purchased_seats * pool.credits_per_seat;
  const hasSeats = pool.purchased_seats > 0;

  return (
    <section
      aria-label={t.poolTitle}
      className="bft-pool-strip"
      data-testid="bft-team-pool-strip"
    >
      <div className="bft-pool-strip-row">
        <div className="bft-pool-strip-metrics">
          <span className="bft-pool-strip-title">{t.poolTitle}</span>
          {hasAdminTotals ? (
            <>
              <span className="bft-pool-strip-total">
                {seatBased
                  ? t.poolFormula(
                      perSeatLabel,
                      pool.purchased_seats,
                      formatCreditsUsd(total)
                    )
                  : t.poolTotal(formatCreditsUsd(total))}
              </span>
              <span aria-hidden="true" className="bft-pool-strip-sep">
                ·
              </span>
              <span>
                {t.poolUsedRemaining(
                  formatCreditsUsd(used),
                  formatCreditsUsd(remaining)
                )}
              </span>
            </>
          ) : hasSeats ? (
            <span className="bft-pool-strip-total">
              {t.poolSeatsSummary(pool.purchased_seats, perSeatLabel)}
            </span>
          ) : null}
        </div>
        {resetDate ? (
          <span className="bft-member-ws-email">{t.poolResets(resetDate)}</span>
        ) : null}
      </div>
      {hasAdminTotals ? (
        <div aria-hidden="true" className="bft-pool-bar">
          <div
            className={`bft-pool-bar-fill${remaining <= 0 && total > 0 ? " bft-pool-bar-fill-full" : ""}`}
            style={{ width: `${percent}%` }}
          />
        </div>
      ) : null}
      <div className="bft-pool-strip-notes">
        <span>{pool.cft_billed_separately ? t.poolNote : t.poolSharedNote}</span>
        {overSeats ? (
          <span>{t.poolOverSeatsNote(pool.member_count, pool.purchased_seats)}</span>
        ) : null}
      </div>
    </section>
  );
}

function MembersTable({
  data,
  showTeamWorkspace,
  canBind,
  canUnbind,
  canAdjustCap,
  onChangeRole,
  onRemove,
  onBind,
  onUnbind,
  onInvite,
  onAdjustCap,
}: {
  data: BftMembers | undefined;
  showTeamWorkspace: boolean;
  canBind: boolean;
  canUnbind: boolean;
  canAdjustCap: boolean;
  onChangeRole: (member: BftMember, role: BftOrgRole) => void;
  onRemove: (member: BftMember) => void;
  onBind: (member: BftMember) => void;
  onUnbind: (member: BftMember) => void;
  onInvite: InviteAction | undefined;
  onAdjustCap: (member: BftMember) => void;
}) {
  const manage = data?.viewer.can_manage ?? false;
  return (
    <section aria-labelledby="bft-members-title" className="bft-panel bft-panel-table">
      <div className="bft-panel-header">
        <h2 id="bft-members-title">{t.listTitle}</h2>
        {data ? <span className="bft-count">{data.members.length}</span> : null}
      </div>
      {!data ? (
        <div className="bft-rows-skeleton">
          {Array.from({ length: 5 }, (_, index) => (
            <Skeleton height={14} key={index} />
          ))}
        </div>
      ) : data.members.length === 0 ? (
        <p className="bft-quiet">{t.empty}</p>
      ) : (
        <ScrollArea
          className="bft-panel-scroll"
          edgeEffect="none"
          orientation="vertical"
          scrollbarVisibility="hover"
          viewportClassName="bft-scroll-viewport"
        >
          <table
            className={`bft-table bft-members${showTeamWorkspace ? " bft-members-with-team" : ""}`}
          >
            <thead>
              <tr>
                <th scope="col">{t.columnName}</th>
                {!showTeamWorkspace ? (
                  <th className="bft-col-contact" scope="col">
                    {t.columnContact}
                  </th>
                ) : null}
                <th className="bft-col-member-role" scope="col">
                  {t.columnRole}
                </th>
                {showTeamWorkspace ? (
                  <>
                    <th className="bft-col-team-ws" scope="col">
                      {t.columnTeamWorkspace}
                    </th>
                    <th className="bft-col-credits" scope="col">
                      {t.columnWorkspaceCredits}
                    </th>
                  </>
                ) : null}
                <th className="bft-col-joined" scope="col">
                  {t.columnJoined}
                </th>
                {manage ? (
                  <th className="bft-col-actions" scope="col">
                    <span className="bft-sr-only">{t.columnActions}</span>
                  </th>
                ) : null}
              </tr>
            </thead>
            <tbody>
              {data.members.map((member) => (
                <MemberRow
                  canAdjustCap={canAdjustCap}
                  canBind={canBind}
                  canUnbind={canUnbind}
                  data={data}
                  key={member.user_id}
                  manage={manage}
                  member={member}
                  onAdjustCap={onAdjustCap}
                  onBind={onBind}
                  onChangeRole={onChangeRole}
                  onRemove={onRemove}
                  onInvite={onInvite}
                  onUnbind={onUnbind}
                  showTeamWorkspace={showTeamWorkspace}
                />
              ))}
            </tbody>
          </table>
        </ScrollArea>
      )}
    </section>
  );
}

function MemberRow({
  data,
  member,
  manage,
  showTeamWorkspace,
  canBind,
  canUnbind,
  canAdjustCap,
  onChangeRole,
  onRemove,
  onBind,
  onUnbind,
  onInvite,
  onAdjustCap,
}: {
  data: BftMembers;
  member: BftMember;
  manage: boolean;
  showTeamWorkspace: boolean;
  canBind: boolean;
  canUnbind: boolean;
  canAdjustCap: boolean;
  onChangeRole: (member: BftMember, role: BftOrgRole) => void;
  onRemove: (member: BftMember) => void;
  onBind: (member: BftMember) => void;
  onUnbind: (member: BftMember) => void;
  onInvite: InviteAction | undefined;
  onAdjustCap: (member: BftMember) => void;
}) {
  const name = memberName(member);
  const contact = member.email ?? member.mobile;
  const provider = member.sso_provider
    ? (t.providers[member.sso_provider] ?? member.sso_provider)
    : undefined;
  const self = member.user_id === data.viewer.user_id;
  const joined = member.joined_at ? formatRelative(member.joined_at) : undefined;
  const roles = grantableRoles(data.viewer);
  const ws = member.team_workspace;
  const redactedOther = !data.viewer.can_manage && !self && ws == null;
  const status = ws?.status ?? "unbound";
  const statusLabel = t.bindingStatuses[status] ?? status;
  const isBound = status !== "unbound";
  const isActive = status === "active";
  const invitePending = PENDING_INVITE_STATUSES.has(status);
  // A pending invitation is withdrawn, not unbound, when the page can do that.
  const canShowUnbind =
    UNBINDABLE_STATUSES.has(status) && canUnbind && !(invitePending && onInvite);
  const inviter = ws?.invited_by_name ?? ws?.invited_by_email;
  const hasCredits = typeof ws?.cap_credits === "number";
  const capCredits = ws?.cap_credits ?? 0;
  const usedCredits = ws?.used_credits ?? 0;
  const usagePercent =
    capCredits > 0 ? Math.min(100, Math.round((usedCredits / capCredits) * 100)) : 100;
  const isCapped = hasCredits && (capCredits === 0 || usedCredits >= capCredits);

  return (
    <tr>
      <td>
        <div className="bft-member-identity">
          <span className="bft-member-name">
            <span className="bft-truncate" title={name}>
              {name}
            </span>
            {self ? <span className="bft-member-you">{t.you}</span> : null}
          </span>
          {showTeamWorkspace && (contact || provider) ? (
            <span className="bft-member-subcontact">
              {contact ? (
                <span className="bft-truncate" title={contact}>
                  {contact}
                </span>
              ) : null}
              {provider ? <span className="bft-tag">{t.sso(provider)}</span> : null}
            </span>
          ) : null}
        </div>
      </td>
      {!showTeamWorkspace ? (
        <td className="bft-col-contact">
          <span className="bft-member-contact">
            <span className="bft-truncate" title={contact ?? undefined}>
              {contact ?? "—"}
            </span>
            {provider ? <span className="bft-tag">{t.sso(provider)}</span> : null}
          </span>
        </td>
      ) : null}
      <td className="bft-col-member-role">
        {canEditRole(data, member) ? (
          <Dropdown
            ariaLabel={t.roleFor(name)}
            items={roles.map((role) => ({ id: role, label: t.roles[role] }))}
            onChange={(role) => {
              if (role !== member.role) onChangeRole(member, role as BftOrgRole);
            }}
            size="xs"
            value={member.role}
            width="content"
          />
        ) : (
          <span className="bft-role-text">{t.roles[member.role]}</span>
        )}
      </td>
      {showTeamWorkspace ? (
        <>
          <td className="bft-col-team-ws">
            {redactedOther ? (
              <span className="bft-member-ws-email">—</span>
            ) : (
              <div className="bft-member-ws-cell">
                <div className="bft-member-ws-status" data-status={status}>
                  <span className="bft-truncate">{statusLabel}</span>
                </div>
                {ws?.comma_email ? (
                  <span
                    className="bft-member-ws-email bft-truncate"
                    title={ws.comma_email}
                  >
                    {ws.comma_email}
                  </span>
                ) : null}
                {invitePending && inviter ? (
                  <span
                    className="bft-member-ws-meta bft-truncate"
                    title={ws?.invited_by_email ?? undefined}
                  >
                    {t.invitedBy(inviter)}
                  </span>
                ) : null}
                {manage && canBind && invitePending && onInvite ? (
                  // A pending invitation is resent or withdrawn; binding again waits until it is answered.
                  <span className="bft-member-inline-actions">
                    <button
                      className="bft-link"
                      onClick={() => onInvite(member, "resendInvite")}
                      type="button"
                    >
                      {t.resendInviteAction}
                    </button>
                    <button
                      className="bft-link"
                      onClick={() => onInvite(member, "revokeInvite")}
                      type="button"
                    >
                      {t.revokeInviteAction}
                    </button>
                  </span>
                ) : manage && canBind ? (
                  <span className="bft-member-inline-actions">
                    <button
                      className="bft-link"
                      onClick={() => onBind(member)}
                      type="button"
                    >
                      {isBound ? t.rebindAction : t.bindAction}
                    </button>
                    {canShowUnbind ? (
                      <button
                        className="bft-link"
                        onClick={() => onUnbind(member)}
                        type="button"
                      >
                        {t.unbindAction}
                      </button>
                    ) : null}
                  </span>
                ) : null}
              </div>
            )}
          </td>
          <td className="bft-col-credits">
            {hasCredits ? (
              <div className="bft-member-usage-cell">
                <div className="bft-member-cap-row">
                  <span className="bft-member-usage-numbers">
                    {formatCreditsUsd(usedCredits)} / {formatCreditsUsd(capCredits)}
                  </span>
                  {ws?.cap_is_custom ? (
                    <span className="bft-tag">{t.capCustomTag}</span>
                  ) : null}
                </div>
                <div className="bft-pool-bar">
                  <div
                    className={`bft-pool-bar-fill${isCapped ? " bft-pool-bar-fill-full" : ""}`}
                    style={{ width: `${usagePercent}%` }}
                  />
                </div>
                {manage && canAdjustCap && isActive ? (
                  <span className="bft-member-inline-actions">
                    <button
                      className="bft-link"
                      onClick={() => onAdjustCap(member)}
                      type="button"
                    >
                      {t.adjustCapAction}
                    </button>
                  </span>
                ) : null}
              </div>
            ) : (
              <span className="bft-member-ws-email">—</span>
            )}
          </td>
        </>
      ) : null}
      <td className="bft-col-joined" title={member.joined_at ?? undefined}>
        {joined ?? "—"}
      </td>
      {manage ? (
        <td className="bft-col-actions">
          {canRemove(data, member) ? (
            <Button
              aria-label={t.removeFor(name)}
              hierarchy="tertiary-gray"
              onPress={() => onRemove(member)}
              size="small"
            >
              {t.remove}
            </Button>
          ) : null}
        </td>
      ) : null}
    </tr>
  );
}

function BindCommaDialog({
  member,
  busy,
  error,
  onBind,
  onInvalid,
  onClose,
}: {
  member: BftMember;
  busy: boolean;
  error: string | undefined;
  onBind: (commaEmail: string) => void;
  onInvalid: (message: string) => void;
  onClose: () => void;
}) {
  const [email, setEmail] = useState(
    member.team_workspace?.comma_email ?? member.email ?? ""
  );

  const submit = () => {
    const trimmed = email.trim();
    if (!trimmed) {
      onInvalid(t.emailRequired);
      return;
    }
    onBind(trimmed);
  };

  return (
    <Dialog
      actions={[
        {
          label: messages.common.cancel,
          hierarchy: "secondary-gray",
          onPress: onClose,
          disabled: busy,
        },
        {
          label: busy ? messages.common.working : t.bindConfirm,
          hierarchy: "primary",
          onPress: submit,
          disabled: busy,
        },
      ]}
      description={t.bindDialogBody(memberName(member))}
      isDismissable={!busy}
      isOpen
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      title={t.bindDialogTitle}
    >
      <div className="bft-form">
        {member.team_workspace?.status === "active" ? (
          <p className="bft-dialog-note">{t.rebindActiveWarning}</p>
        ) : null}
        <InputField
          autoComplete="off"
          className="w-full"
          disabled={busy}
          label={t.bindEmailLabel}
          name="comma_email"
          onChange={(event) => setEmail(event.target.value)}
          placeholder={t.bindEmailPlaceholder}
          type="email"
          value={email}
          wrapperClassName="bft-form-field"
        />
        <DialogError message={error} />
      </div>
    </Dialog>
  );
}

function AdjustCreditCapDialog({
  member,
  defaultCapCredits,
  busy,
  error,
  onSave,
  onReset,
  onInvalid,
  onClose,
}: {
  member: BftMember;
  defaultCapCredits: number;
  busy: boolean;
  error: string | undefined;
  onSave: (capCredits: number) => void;
  onReset: () => void;
  onInvalid: (message: string) => void;
  onClose: () => void;
}) {
  const currentCapCredits = member.team_workspace?.cap_credits ?? defaultCapCredits;
  const usedCredits = member.team_workspace?.used_credits ?? 0;
  const [dollars, setDollars] = useState(() =>
    String(currentCapCredits / MICRO_CREDITS_PER_USD)
  );

  const submit = () => {
    const trimmed = dollars.trim();
    const match = /^(\d+)(?:\.(\d{1,6}))?$/.exec(trimmed);
    if (!match) {
      onInvalid(t.capInvalid);
      return;
    }
    const whole = BigInt(match[1]!);
    const frac = BigInt((match[2] ?? "").padEnd(6, "0"));
    const microCreditsBig = whole * 1_000_000n + frac;
    if (microCreditsBig > BigInt(MAX_CAP_CREDITS)) {
      onInvalid(t.capInvalid);
      return;
    }
    onSave(Number(microCreditsBig));
  };

  return (
    <Dialog
      actions={[
        {
          label: messages.common.cancel,
          hierarchy: "secondary-gray",
          onPress: onClose,
          disabled: busy,
        },
        {
          label: busy ? messages.common.working : t.capConfirm,
          hierarchy: "primary",
          onPress: submit,
          disabled: busy,
        },
      ]}
      description={t.capDialogBody(memberName(member), formatCreditsUsd(usedCredits))}
      isDismissable={!busy}
      isOpen
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      title={t.capDialogTitle}
    >
      <div className="bft-form">
        <InputField
          autoComplete="off"
          className="w-full"
          disabled={busy}
          label={t.capLabel}
          min="0"
          name="cap_usd"
          onChange={(event) => setDollars(event.target.value)}
          placeholder={t.capPlaceholder}
          step="1"
          type="number"
          value={dollars}
          wrapperClassName="bft-form-field"
        />
        <p className="bft-dialog-note">
          <button className="bft-link" disabled={busy} onClick={onReset} type="button">
            {t.capResetDefault(formatCreditsUsd(defaultCapCredits))}
          </button>
        </p>
        <DialogError message={error} />
      </div>
    </Dialog>
  );
}

function InviteDialog({
  orgName,
  roles,
  busy,
  error,
  billingAction,
  onInvite,
  onInvalid,
  onClose,
}: {
  orgName: string;
  roles: BftOrgRole[];
  busy: boolean;
  error: string | undefined;
  billingAction: { href: string; label: string } | undefined;
  onInvite: (invite: { email: string; role: BftOrgRole }) => void;
  onInvalid: (message: string) => void;
  onClose: () => void;
}) {
  const [email, setEmail] = useState("");
  const [role, setRole] = useState<BftOrgRole>("member");

  const submit = () => {
    const trimmed = email.trim();
    if (!trimmed) {
      onInvalid(t.emailRequired);
      return;
    }
    onInvite({ email: trimmed, role });
  };

  return (
    <Dialog
      actions={[
        {
          label: messages.common.cancel,
          hierarchy: "secondary-gray",
          onPress: onClose,
          disabled: busy,
        },
        {
          label: busy ? messages.common.working : t.inviteConfirm,
          hierarchy: "primary",
          onPress: submit,
          disabled: busy,
        },
      ]}
      description={t.inviteBody(orgName)}
      isDismissable={!busy}
      isOpen
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      title={t.inviteTitle}
    >
      <div className="bft-form">
        <InputField
          autoComplete="off"
          disabled={busy}
          label={t.emailLabel}
          name="email"
          onChange={(event) => setEmail(event.target.value)}
          placeholder={t.emailPlaceholder}
          type="email"
          value={email}
          className="w-full"
          wrapperClassName="bft-form-field"
        />
        <Dropdown
          className="bft-form-field"
          disabled={busy}
          items={roles.map((option) => ({
            id: option,
            label: t.roles[option],
            subtitle: t.roleHints[option],
          }))}
          label={t.roleLabel}
          onChange={(value) => setRole(value as BftOrgRole)}
          size="sm"
          value={role}
        />
        <DialogError message={error} />
        {billingAction ? (
          <p className="bft-dialog-note">
            <a
              className="bft-link"
              href={billingAction.href}
              onClick={(event) => {
                spaLinkClick(event);
                if (event.defaultPrevented) onClose();
              }}
            >
              {billingAction.label}
            </a>
          </p>
        ) : null}
      </div>
    </Dialog>
  );
}
