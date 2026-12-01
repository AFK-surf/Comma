import { getActiveCommaConfig } from "@comma/config";
import { useCall } from "@comma/core-client";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { Dialog } from "@comma/ui/components/dialog";
import { useState } from "react";
import { openNativePlatformExternalUrl } from "../nativePlatformActions";
import { useWorkspacePreference, useWorkspaces } from "./activeWorkspace";

type Step =
  | { kind: "confirm" }
  | { kind: "type-email" }
  | { kind: "subscription" }
  | { kind: "sole-owner"; orgs: string[] }
  | { kind: "code"; challengeId: string };

function errorCode(error: unknown): string | undefined {
  const code = (error as { code?: unknown } | null)?.code;
  return typeof code === "string" ? code : undefined;
}

/** The organizations the core says the account alone owns (`sole_owner_must_transfer`'s `detail.orgs`). */
function soleOwnerOrgs(error: unknown): string[] {
  const orgs = (error as { detail?: { orgs?: unknown } } | null)?.detail?.orgs;
  return Array.isArray(orgs)
    ? orgs.filter((name): name is string => typeof name === "string")
    : [];
}

/**
 * Settings › Danger zone › Delete account: confirm, type the account email, get a code by email, delete with it. A subscription that still
 * renews blocks deletion until renewal is turned off in the billing portal, and so does being the only owner of an
 * organization, until its ownership is transferred. While the account is in team workspaces, the first step says
 * that deleting the account deletes only personal workspaces: each team workspace stays with its organization, and
 * the person loses access to it. Once deleted, the session ends and the app shows sign-in.
 */
export function AccountDeletionDialog({
  email,
  onClose,
}: {
  email: string;
  onClose: () => void;
}) {
  const m = useCommaMessages();
  const locale = useCommaLocale();
  const workspaces = useWorkspaces();
  const call = useCall();
  const workspace = useWorkspacePreference();
  const [step, setStep] = useState<Step>({ kind: "confirm" });
  const [code, setCode] = useState("");
  const [typedEmail, setTypedEmail] = useState("");
  const [pending, setPending] = useState(false);
  const [error, setError] = useState<string>();

  const run = async (work: () => Promise<void>) => {
    setPending(true);
    setError(undefined);
    try {
      await work();
    } catch (failure) {
      const reason = errorCode(failure);
      if (reason === "subscription_active") setStep({ kind: "subscription" });
      else if (reason === "sole_owner_must_transfer")
        setStep({ kind: "sole-owner", orgs: soleOwnerOrgs(failure) });
      else if (reason === "invalid_verification_code")
        setError(m.settings_delete_account_invalid_code());
      else if (reason === "rate_limited")
        setError(m.settings_delete_account_rate_limited());
      else setError(m.settings_delete_account_failed());
    } finally {
      setPending(false);
    }
  };

  const sendCode = () =>
    void run(async () => {
      const { challengeId } = await call("accountDeletion.requestCode", {});
      setCode("");
      setStep({ kind: "code", challengeId });
    });

  const deleteAccount = (challengeId: string) =>
    void run(async () => {
      await call("accountDeletion.delete", { challengeId, code });
      onClose();
    });

  const openPortal = () =>
    void run(async () => {
      if (!workspace) return;
      const config = getActiveCommaConfig();
      const session = await call("billing.portal", {
        workspace,
        return: { apiBase: config.apiBaseUrl, environment: config.channel },
      });
      await openNativePlatformExternalUrl(session.url);
      onClose();
    });

  const cancel = {
    label: m.settings_profile_cancel(),
    hierarchy: "secondary-gray" as const,
    onPress: onClose,
  };
  const shared = {
    isOpen: true,
    isDismissable: !pending,
    onOpenChange: (open: boolean) => {
      if (!open) onClose();
    },
  };

  const list = (names: string[]) =>
    new Intl.ListFormat(locale, { type: "conjunction" }).format(names);

  if (step.kind === "sole-owner")
    return (
      <Dialog
        {...shared}
        title={m.settings_delete_account_sole_owner_title()}
        description={
          step.orgs.length > 0
            ? m.settings_delete_account_sole_owner_description({
                orgs: list(step.orgs),
              })
            : m.settings_delete_account_sole_owner_description_unnamed()
        }
        actions={[
          {
            label: m.common_close(),
            hierarchy: "primary",
            onPress: onClose,
          },
        ]}
      />
    );

  if (step.kind === "subscription")
    return (
      <Dialog
        {...shared}
        title={m.settings_delete_account_subscription_title()}
        description={m.settings_delete_account_subscription_description()}
        actions={[
          cancel,
          {
            label: m.settings_delete_account_manage_subscription(),
            hierarchy: "primary",
            disabled: pending || !workspace,
            onPress: openPortal,
          },
        ]}
      />
    );

  if (step.kind === "type-email")
    return (
      <Dialog
        {...shared}
        variant="input"
        title={m.settings_delete_account()}
        description={m.settings_delete_account_type_email_description({ email })}
        input={{
          "aria-label": m.settings_delete_account_type_email_label(),
          autoFocus: true,
          value: typedEmail,
          onChange: (event) => {
            setTypedEmail(event.target.value);
            setError(undefined);
          },
          ...(error ? { errorMessage: error } : {}),
        }}
        actions={[
          cancel,
          {
            label: m.settings_delete_account_send_code(),
            hierarchy: "destructive",
            disabled:
              pending || typedEmail.trim().toLowerCase() !== email.trim().toLowerCase(),
            onPress: sendCode,
          },
        ]}
      />
    );

  if (step.kind === "code")
    return (
      <Dialog
        {...shared}
        variant="input"
        title={m.settings_delete_account()}
        description={m.settings_delete_account_code_description({ email })}
        input={{
          "aria-label": m.settings_delete_account_code_label(),
          autoFocus: true,
          maxLength: 6,
          value: code,
          onChange: (event) => {
            setCode(event.target.value.replace(/\D/g, ""));
            setError(undefined);
          },
          ...(error ? { errorMessage: error } : {}),
        }}
        actions={[
          cancel,
          {
            label: m.settings_delete_account_confirm(),
            hierarchy: "destructive",
            disabled: pending || code.length !== 6,
            onPress: () => deleteAccount(step.challengeId),
          },
        ]}
      />
    );

  const teamWorkspaces =
    workspaces?.status === "ready"
      ? workspaces.workspaces
          .filter((listed) => listed.kind === "team")
          .map((listed) => listed.name)
      : [];

  return (
    <Dialog
      {...shared}
      title={m.settings_delete_account()}
      description={
        error ?? (
          <>
            {m.settings_delete_account_confirm_description({ email })}
            {teamWorkspaces.length > 0 ? (
              <span className="mt-md block">
                {teamWorkspaces.length === 1
                  ? m.settings_delete_account_team_workspace({
                      workspace: teamWorkspaces[0] ?? "",
                    })
                  : m.settings_delete_account_team_workspaces({
                      workspaces: list(teamWorkspaces),
                    })}
              </span>
            ) : null}
          </>
        )
      }
      actions={[
        cancel,
        {
          label: m.settings_delete_account_continue(),
          hierarchy: "destructive",
          disabled: pending,
          onPress: () => {
            setTypedEmail("");
            setError(undefined);
            setStep({ kind: "type-email" });
          },
        },
      ]}
    />
  );
}
