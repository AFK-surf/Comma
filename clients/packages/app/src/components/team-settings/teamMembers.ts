import { DISPLAY_CREDITS_DIVISOR } from "@comma/core/billing-display";
// Settings › Team Workspace › Members: what a member row says and which writes the viewer may make on it. The server
// decides every write (`BridgeForTeams.TeamWorkspaceAdminMembers`); these rules only keep the menu to what it would
// allow: an owner acts on anyone and grants any role, an admin acts only on plain members, nobody pauses or removes
// themselves.
import type { TeamAdminMember, TeamOrgRole } from "@comma/core-client";
import type { BadgeColor } from "@comma/ui/components/Badge";
import type { Messages } from "./teamSettingsPrimitives";

/** The company workspace of a member as the row shows it. */
export type MemberBindingState = "active" | "pending" | "paused" | "none";

const pendingStatuses = new Set([
  "pending_signup",
  "pending_acceptance",
  "provisioning",
]);
const pausedStatuses = new Set(["suspended", "unbound"]);

export function memberBindingState(member: TeamAdminMember): MemberBindingState {
  const status = member.binding?.binding_status;
  if (!status) return "none";
  if (status === "active") return "active";
  if (pendingStatuses.has(status)) return "pending";
  if (pausedStatuses.has(status)) return "paused";
  return "none";
}

export function bindingBadge(
  m: Messages,
  state: MemberBindingState
): { label: string; color: BadgeColor } {
  switch (state) {
    case "active":
      return { label: m.team_settings_binding_active(), color: "success" };
    case "pending":
      return { label: m.team_settings_binding_pending(), color: "warning" };
    case "paused":
      return { label: m.team_settings_binding_paused(), color: "gray" };
    default:
      return { label: m.team_settings_binding_none(), color: "gray" };
  }
}

export function memberName(member: TeamAdminMember): string {
  return member.name ?? member.email ?? member.bft_user_id;
}

export type MemberAction =
  | { kind: "role"; role: TeamOrgRole }
  | { kind: "cap" }
  | { kind: "pause" }
  | { kind: "reinvite" }
  | { kind: "remove" };

/** The menu group of an action: role changes, then the workspace, then removal on its own. */
export function memberActionGroup(
  action: MemberAction
): "role" | "workspace" | "remove" {
  return action.kind === "role"
    ? "role"
    : action.kind === "remove"
      ? "remove"
      : "workspace";
}

/** The writes `viewer` may make on `member`, in menu order. */
export function memberActions(
  viewer: TeamOrgRole,
  member: TeamAdminMember
): MemberAction[] {
  const reaches =
    viewer === "owner" || (viewer === "admin" && member.role === "member");
  if (!reaches) return [];
  const actions: MemberAction[] = [];
  // Only an owner grants or takes away admin and owner; an admin could only make a member a member.
  if (viewer === "owner") {
    for (const role of ["owner", "admin", "member"] as const)
      if (role !== member.role) actions.push({ kind: "role", role });
  }
  const state = memberBindingState(member);
  const binding = member.binding?.binding_status;
  // A provisioning binding refuses a cap change (`binding_provisioning`) until it is active.
  if (state === "active" || (state === "pending" && binding !== "provisioning"))
    actions.push({ kind: "cap" });
  if (!member.is_self) {
    if (state === "active" || state === "pending") actions.push({ kind: "pause" });
    else if (member.email) actions.push({ kind: "reinvite" });
    actions.push({ kind: "remove" });
  }
  return actions;
}

/** Convert a display credit input to the API's integer micro-credits. */
export function parseCreditAmount(text: string): number | null {
  const match = /^(\d{1,13})(?:\.(\d{0,3}))?$/.exec(text.trim());
  if (!match) return null;
  const credits =
    Number(match[1]) * DISPLAY_CREDITS_DIVISOR +
    Number((match[2] ?? "").padEnd(3, "0"));
  return Number.isSafeInteger(credits) ? credits : null;
}

export function creditAmountInput(microCredits: number): string {
  return String(microCredits / DISPLAY_CREDITS_DIVISOR);
}

/**
 * Credits ($1 = 1,000,000) as US dollars with a plain `$` in every language. `cents` keeps two decimals so
 * amounts line up down a column; otherwise a whole amount drops them ("$50").
 */
export function formatUsd(locale: string, credits: number, cents = false): string {
  const whole = credits % 1_000_000 === 0;
  return new Intl.NumberFormat(locale, {
    style: "currency",
    currency: "USD",
    currencyDisplay: "narrowSymbol",
    minimumFractionDigits: cents || !whole ? 2 : 0,
    maximumFractionDigits: 2,
  }).format(credits / 1_000_000);
}

const emailPattern = /^[^\s@]+@[^\s@]+$/;

export function validEmail(text: string): boolean {
  const email = text.trim();
  return email.length <= 320 && emailPattern.test(email);
}

/** What a refused member write says, by the server's code. */
export function memberWriteError(m: Messages, code: string | undefined): string {
  switch (code) {
    case "invalid_email":
      return m.team_settings_email_invalid();
    case "invalid_cap":
      return m.team_settings_cap_invalid();
    case "owner_required":
    case "insufficient_role":
    case "forbidden":
      return m.team_settings_member_error_owner_required();
    case "member_not_found":
      return m.team_settings_member_error_not_found();
    case "binding_not_found":
      return m.team_settings_member_error_no_binding();
    case "last_owner":
    case "sole_owner_must_transfer":
      return m.team_settings_member_error_last_owner();
    case "cannot_target_self":
      return m.team_settings_member_error_self();
    case "already_member":
      return m.team_settings_member_error_already_member();
    case "already_bound":
      return m.team_settings_member_error_already_bound();
    case "comma_account_already_bound":
      return m.team_settings_member_error_account_bound();
    case "member_inactive":
      return m.team_settings_member_error_inactive();
    case "binding_provisioning":
      return m.team_settings_member_error_provisioning();
    case "team_seat_limit_reached":
      return m.team_settings_member_error_seat_limit();
    case "teams_subscription_required":
    case "billing_account_not_found":
      return m.team_settings_member_error_subscription();
    case "rate_limited":
    case "invite_rate_limited":
      return m.team_settings_member_error_rate_limited();
    default:
      return m.team_settings_member_error_failed();
  }
}

/** A write CFT committed but whose billing or workspace side converges later. */
export const pendingSync = (answer: unknown): boolean =>
  typeof answer === "object" &&
  answer !== null &&
  (answer as { sync?: unknown }).sync === "pending_sync";
