// Settings › Team Workspace › Members: the dialogs of the member writes. Each one makes one `teamAdmin.*` call; the
// core reads the org and the shown member page again after it, so the page shows what the server now holds.
import { useCall, type TeamAdminMember, type TeamOrgRole } from "@comma/core-client";
import { Button } from "@comma/ui/components/Button";
import { Collapse, CollapseContent } from "@comma/ui/components/collapse";
import { Dialog } from "@comma/ui/components/dialog";
import { ChevronDownSmallIcon } from "@comma/ui/components/icons";
import { InputField } from "@comma/ui/components/input";
import { SettingsControlView } from "@comma/ui/components/settings-panel";
import { toast } from "@comma/ui/components/toast";
import { useState, type ReactNode } from "react";
import { MemberAvatar } from "./MemberAvatar";
import {
  dollarsToCredits,
  formatUsd,
  memberName,
  memberWriteError,
  pendingSync,
  validEmail,
} from "./teamMembers";
import {
  codeOf,
  roleLabel,
  type Messages,
  type TeamSettingsContext,
} from "./teamSettingsPrimitives";

function useWrite(m: Messages) {
  const [pending, setPending] = useState(false);
  const [error, setError] = useState<string>();
  const [code, setCode] = useState<string>();
  const run = async (
    write: () => Promise<unknown>,
    done: (answer: unknown) => void
  ) => {
    setPending(true);
    setError(undefined);
    setCode(undefined);
    try {
      const answer = await write();
      if (pendingSync(answer)) toast.info(m.team_settings_member_pending_sync());
      done(answer);
    } catch (failure) {
      setCode(codeOf(failure));
      setError(memberWriteError(m, codeOf(failure)));
    } finally {
      setPending(false);
    }
  };
  return { pending, error, code, setError, run };
}

function ErrorLine({ error }: { error: string | undefined }) {
  return error ? (
    <p className="m-0 text-sm text-error-primary" role="alert">
      {error}
    </p>
  ) : null;
}

/** The member a dialog acts on, set apart from the copy so it can be checked before confirming. */
function MemberCard({ member }: { member: TeamAdminMember }) {
  const name = memberName(member);
  return (
    <div className="flex min-w-0 items-center gap-md">
      <span aria-hidden="true" className="inline-flex shrink-0">
        <MemberAvatar member={member} name={name} />
      </span>
      <div className="flex min-w-0 flex-col">
        <span className="truncate text-sm font-medium text-primary" title={name}>
          {name}
        </span>
        {member.email && member.email !== name ? (
          <span className="truncate text-xs text-tertiary" title={member.email}>
            {member.email}
          </span>
        ) : null}
      </div>
    </div>
  );
}

function Effects({ items }: { items: string[] }) {
  return (
    <ul className="m-0 flex list-disc flex-col gap-xs ps-xl text-sm text-secondary marker:text-fg-quaternary">
      {items.map((item) => (
        <li key={item}>{item}</li>
      ))}
    </ul>
  );
}

const close = (onClose: () => void) => (open: boolean) => {
  if (!open) onClose();
};

export function TeamInviteDialog({
  ctx,
  orgName,
  defaultCap,
  onClose,
  onAddSeats,
}: {
  ctx: TeamSettingsContext;
  orgName: string;
  defaultCap: number | null;
  onClose: () => void;
  /** Opens the seat dialog in place of this one, when the org sells its seats and the viewer may buy them. */
  onAddSeats?: () => void;
}) {
  const { m, locale } = ctx;
  const call = useCall();
  const owner = ctx.value?.overview?.general.my_role === "owner";
  const [email, setEmail] = useState("");
  const [role, setRole] = useState<TeamOrgRole>("member");
  const [cap, setCap] = useState("");
  const [otherAccount, setOtherAccount] = useState(false);
  const [commaEmail, setCommaEmail] = useState("");
  const [touched, setTouched] = useState(false);
  const write = useWrite(m);

  const emailOk = validEmail(email);
  const capCredits = cap.trim() === "" ? null : dollarsToCredits(cap);
  const capOk = cap.trim() === "" || capCredits !== null;
  const commaOk = !otherAccount || commaEmail.trim() === "" || validEmail(commaEmail);
  const ready = emailOk && capOk && commaOk;

  const send = () => {
    setTouched(true);
    if (!ready) return;
    const to = email.trim();
    void write.run(
      () =>
        call("teamAdmin.inviteMember", {
          workspace: ctx.workspace,
          email: to,
          ...(owner ? { role } : {}),
          ...(capCredits !== null ? { capCredits } : {}),
          ...(otherAccount && commaEmail.trim()
            ? { commaEmail: commaEmail.trim() }
            : {}),
        }),
      (answer) => {
        const unchanged = (answer as { outcome?: unknown }).outcome === "unchanged";
        if (unchanged) toast.info(m.team_settings_invite_unchanged({ email: to }));
        else toast.success(m.team_settings_invited({ email: to }));
        onClose();
      }
    );
  };

  return (
    <Dialog
      actions={[
        {
          label: m.settings_profile_cancel(),
          hierarchy: "secondary-gray",
          onPress: onClose,
        },
        {
          label: m.team_settings_invite_send(),
          hierarchy: "primary",
          disabled: write.pending || (touched && !ready) || email.trim() === "",
          onPress: send,
        },
      ]}
      description={m.team_settings_invite_description({ org: orgName })}
      isDismissable={!write.pending}
      isOpen
      onOpenChange={close(onClose)}
      title={m.team_settings_invite_title()}
    >
      <div className="flex flex-col gap-lg">
        <InputField
          autoComplete="off"
          // oxlint-disable-next-line jsx-a11y/no-autofocus -- opens to the field it asks for, as the Dialog's own input does
          autoFocus
          className="w-full"
          label={m.team_settings_invite_email()}
          maxLength={320}
          onChange={(event) => {
            setEmail(event.target.value);
            write.setError(undefined);
          }}
          placeholder={m.team_settings_invite_email_placeholder()}
          type="email"
          value={email}
          {...(touched && !emailOk && email.trim() !== ""
            ? { errorMessage: m.team_settings_email_invalid() }
            : {})}
        />
        <div className="flex flex-col gap-sm">
          <span className="text-sm font-medium text-secondary">
            {m.team_settings_invite_role()}
          </span>
          {owner ? (
            <SettingsControlView
              control={{
                type: "segmented",
                items: [
                  { id: "member", label: roleLabel(m, "member") },
                  { id: "admin", label: roleLabel(m, "admin") },
                ],
                value: role,
                onChange: (id) => setRole(id === "admin" ? "admin" : "member"),
              }}
              label={m.team_settings_invite_role()}
            />
          ) : (
            <p className="m-0 text-sm text-tertiary">
              {m.team_settings_invite_role_admin_hint()}
            </p>
          )}
        </div>
        <InputField
          hint={
            defaultCap === null
              ? m.team_settings_invite_cap_hint_plain()
              : m.team_settings_invite_cap_hint({
                  cap: formatUsd(locale, defaultCap),
                })
          }
          className="w-full"
          inputMode="decimal"
          label={m.team_settings_invite_cap()}
          leadingIcon={<span className="text-sm text-quaternary">$</span>}
          maxLength={16}
          onChange={(event) => setCap(event.target.value)}
          placeholder={m.team_settings_invite_cap_placeholder()}
          value={cap}
          {...(touched && !capOk
            ? { errorMessage: m.team_settings_cap_invalid() }
            : {})}
        />
        <Collapse onOpenChange={setOtherAccount} open={otherAccount}>
          <Button
            aria-expanded={otherAccount}
            className="w-fit"
            hierarchy="link-gray"
            iconTrailing={
              <ChevronDownSmallIcon
                aria-hidden
                {...(otherAccount ? { className: "rotate-180" } : {})}
              />
            }
            onPress={() => setOtherAccount(!otherAccount)}
            size="medium"
          >
            {m.team_settings_invite_comma_email_toggle()}
          </Button>
          <CollapseContent className="pt-md">
            <InputField
              autoComplete="off"
              className="w-full"
              hint={m.team_settings_invite_comma_email_hint()}
              label={m.team_settings_invite_comma_email()}
              maxLength={320}
              onChange={(event) => setCommaEmail(event.target.value)}
              placeholder={m.team_settings_invite_email_placeholder()}
              type="email"
              value={commaEmail}
              {...(touched && !commaOk
                ? { errorMessage: m.team_settings_email_invalid() }
                : {})}
            />
          </CollapseContent>
        </Collapse>
        <ErrorLine error={write.error} />
        {write.code === "team_seat_limit_reached" && onAddSeats ? (
          <Button
            className="w-fit"
            hierarchy="link-color"
            onPress={onAddSeats}
            size="medium"
          >
            {m.team_settings_seats_add()}
          </Button>
        ) : null}
      </div>
    </Dialog>
  );
}

export function TeamCapDialog({
  ctx,
  member,
  defaultCap,
  onClose,
}: {
  ctx: TeamSettingsContext;
  member: TeamAdminMember;
  defaultCap: number | null;
  onClose: () => void;
}) {
  const { m, locale } = ctx;
  const call = useCall();
  const usage = member.usage;
  const custom = usage?.cap_is_custom === true && usage.cap_credits !== null;
  const [amount, setAmount] = useState(
    custom ? String((usage.cap_credits ?? 0) / 1_000_000) : ""
  );
  const [touched, setTouched] = useState(false);
  const write = useWrite(m);
  const credits = dollarsToCredits(amount);
  const target = { workspace: ctx.workspace, bftUserId: member.bft_user_id };

  const save = () => {
    setTouched(true);
    if (credits === null) return;
    void write.run(
      () => call("teamAdmin.updateMemberCap", { ...target, capCredits: credits }),
      () => {
        toast.success(m.team_settings_cap_saved());
        onClose();
      }
    );
  };
  const reset = () =>
    void write.run(
      () => call("teamAdmin.updateMemberCap", { ...target, resetToDefault: true }),
      () => {
        toast.success(m.team_settings_cap_reset_done());
        onClose();
      }
    );

  const now = custom
    ? m.team_settings_cap_now_custom({
        cap: formatUsd(locale, usage.cap_credits ?? 0),
      })
    : defaultCap === null
      ? m.team_settings_cap_now_default_plain()
      : m.team_settings_cap_now_default({ cap: formatUsd(locale, defaultCap) });

  return (
    <Dialog
      actions={[
        {
          label: m.settings_profile_cancel(),
          hierarchy: "secondary-gray",
          onPress: onClose,
        },
        ...(custom
          ? [
              {
                label: m.team_settings_cap_reset(),
                hierarchy: "secondary-gray" as const,
                shortcut: false as const,
                disabled: write.pending,
                onPress: reset,
              },
            ]
          : []),
        {
          label: m.settings_profile_save(),
          hierarchy: "primary",
          disabled:
            write.pending || amount.trim() === "" || (touched && credits === null),
          onPress: save,
        },
      ]}
      description={m.team_settings_cap_description({ name: memberName(member) })}
      isDismissable={!write.pending}
      isOpen
      onOpenChange={close(onClose)}
      title={m.team_settings_cap_title()}
    >
      <div className="flex flex-col gap-lg">
        <InputField
          // oxlint-disable-next-line jsx-a11y/no-autofocus -- opens to the field it asks for, as the Dialog's own input does
          autoFocus
          className="w-full"
          hint={now}
          inputMode="decimal"
          label={m.team_settings_cap_amount()}
          leadingIcon={<span className="text-sm text-quaternary">$</span>}
          maxLength={16}
          onChange={(event) => {
            setAmount(event.target.value);
            write.setError(undefined);
          }}
          value={amount}
          {...(touched && credits === null && amount.trim() !== ""
            ? { errorMessage: m.team_settings_cap_invalid() }
            : {})}
        />
        <ErrorLine error={write.error} />
      </div>
    </Dialog>
  );
}

function ConfirmDialog({
  title,
  description,
  member,
  effects,
  confirm,
  destructive,
  pending,
  error,
  onConfirm,
  onClose,
  cancel,
}: {
  title: string;
  description: string;
  member: TeamAdminMember;
  effects: string[];
  confirm: string;
  destructive: boolean;
  pending: boolean;
  error: string | undefined;
  onConfirm: () => void;
  onClose: () => void;
  cancel: string;
}): ReactNode {
  return (
    <Dialog
      actions={[
        { label: cancel, hierarchy: "secondary-gray", onPress: onClose },
        {
          label: confirm,
          hierarchy: destructive ? "destructive" : "primary",
          disabled: pending,
          onPress: onConfirm,
        },
      ]}
      description={description}
      isDismissable={!pending}
      isOpen
      onOpenChange={close(onClose)}
      title={title}
    >
      <div className="flex flex-col gap-lg">
        <MemberCard member={member} />
        {effects.length > 0 ? <Effects items={effects} /> : null}
        <ErrorLine error={error} />
      </div>
    </Dialog>
  );
}

/** Making someone an owner, or an owner giving up their own rank: both need saying what follows first. */
export function TeamRoleDialog({
  ctx,
  member,
  role,
  orgName,
  onClose,
}: {
  ctx: TeamSettingsContext;
  member: TeamAdminMember;
  role: TeamOrgRole;
  orgName: string;
  onClose: () => void;
}) {
  const { m } = ctx;
  const call = useCall();
  const write = useWrite(m);
  const makeOwner = role === "owner";
  return (
    <ConfirmDialog
      cancel={m.settings_profile_cancel()}
      confirm={
        makeOwner
          ? m.team_settings_owner_confirm()
          : m.team_settings_demote_self_confirm()
      }
      description={
        makeOwner
          ? m.team_settings_owner_confirm_body({ org: orgName })
          : m.team_settings_demote_self_body({ org: orgName })
      }
      destructive={!makeOwner}
      effects={
        makeOwner
          ? [m.team_settings_owner_effect_rights(), m.team_settings_owner_effect_stay()]
          : []
      }
      error={write.error}
      member={member}
      onClose={onClose}
      onConfirm={() =>
        void write.run(
          () =>
            call("teamAdmin.updateMemberRole", {
              workspace: ctx.workspace,
              bftUserId: member.bft_user_id,
              role,
            }),
          () => {
            toast.success(
              m.team_settings_role_saved({
                name: memberName(member),
                role: roleLabel(m, role),
              })
            );
            onClose();
          }
        )
      }
      pending={write.pending}
      title={
        makeOwner
          ? m.team_settings_owner_confirm_title()
          : m.team_settings_demote_self_title()
      }
    />
  );
}

/** Pause keeps the membership and the seat; remove takes both away. The two say so side by side. */
export function TeamMemberExitDialog({
  ctx,
  member,
  kind,
  orgName,
  onClose,
}: {
  ctx: TeamSettingsContext;
  member: TeamAdminMember;
  kind: "pause" | "remove";
  orgName: string;
  onClose: () => void;
}) {
  const { m } = ctx;
  const call = useCall();
  const write = useWrite(m);
  const name = memberName(member);
  const target = { workspace: ctx.workspace, bftUserId: member.bft_user_id };
  const pause = kind === "pause";
  return (
    <ConfirmDialog
      cancel={m.settings_profile_cancel()}
      confirm={
        pause ? m.team_settings_pause_confirm() : m.team_settings_remove_confirm()
      }
      description={
        pause
          ? m.team_settings_pause_body({ org: orgName })
          : m.team_settings_remove_body({ org: orgName })
      }
      // Pausing is undone by inviting again; removing takes the seat and membership away.
      destructive={!pause}
      effects={
        pause
          ? [
              m.team_settings_pause_effect_access(),
              m.team_settings_pause_effect_data({ org: orgName }),
              m.team_settings_pause_effect_seat(),
            ]
          : [
              m.team_settings_remove_effect_archive({ org: orgName }),
              m.team_settings_remove_effect_seat(),
              m.team_settings_remove_effect_rejoin(),
            ]
      }
      error={write.error}
      member={member}
      onClose={onClose}
      onConfirm={() =>
        void write.run(
          () =>
            pause
              ? call("teamAdmin.unbindMember", target)
              : call("teamAdmin.removeMember", target),
          () => {
            toast.success(
              pause
                ? m.team_settings_paused({ name })
                : m.team_settings_removed({ name })
            );
            onClose();
          }
        )
      }
      pending={write.pending}
      title={pause ? m.team_settings_pause_title() : m.team_settings_remove_title()}
    />
  );
}
