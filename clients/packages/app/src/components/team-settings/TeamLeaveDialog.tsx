import { getWorkspaceCapabilities } from "@comma/core/contract";
// Leave a Team Workspace: what leaving does, then `POST …/leave`. The org's only owner cannot leave
// (`sole_owner_must_transfer`, or `last_owner` from a member write): the dialog says so and leads to Members.
import { useCall } from "@comma/core-client";
import { Dialog } from "@comma/ui/components/dialog";
import { toast } from "@comma/ui/components/toast";
import { useState } from "react";
import { useSelectWorkspace, useWorkspaces } from "../activeWorkspace";
import { useCommaSettingsOverlay } from "../settingsOverlay";
import type { TeamSettingsContext } from "./teamSettingsPrimitives";

const soleOwnerCodes = new Set(["sole_owner_must_transfer", "last_owner"]);

export function TeamLeaveDialog({
  ctx,
  orgName,
  soleOwner,
  onClose,
  onOpenMembers,
}: {
  ctx: TeamSettingsContext;
  orgName: string;
  soleOwner: boolean;
  onClose: () => void;
  onOpenMembers: () => void;
}) {
  const { m } = ctx;
  const call = useCall();
  const workspaces = useWorkspaces();
  const select = useSelectWorkspace();
  const { closeSettings } = useCommaSettingsOverlay();
  const [blocked, setBlocked] = useState(soleOwner);
  const [pending, setPending] = useState(false);
  const [error, setError] = useState<string>();

  const leave = async () => {
    setPending(true);
    setError(undefined);
    try {
      await call("teamAdmin.leave", { workspace: ctx.workspace });
      // The app goes on in another workspace the account has, a personal one first.
      const others = workspaces?.workspaces.filter((w) => w.id !== ctx.workspace) ?? [];
      const next =
        others.find((w) => getWorkspaceCapabilities(w).has("autoRecoverWorkspace")) ??
        others[0];
      if (next) select(next.id);
      toast.success(m.team_settings_left({ org: orgName }));
      onClose();
      closeSettings();
    } catch (failure) {
      const code =
        typeof failure === "object" && failure !== null && "code" in failure
          ? String((failure as { code: unknown }).code)
          : "";
      if (soleOwnerCodes.has(code)) setBlocked(true);
      else setError(m.team_settings_leave_failed());
    } finally {
      setPending(false);
    }
  };

  if (blocked) {
    return (
      <Dialog
        actions={[
          {
            label: m.settings_profile_cancel(),
            hierarchy: "secondary-gray",
            onPress: onClose,
          },
          {
            label: m.team_settings_go_to_members(),
            hierarchy: "primary",
            onPress: onOpenMembers,
          },
        ]}
        description={m.team_settings_sole_owner_body({ org: orgName })}
        isDismissable
        isOpen
        onOpenChange={(open) => {
          if (!open) onClose();
        }}
        title={m.team_settings_sole_owner_title()}
      />
    );
  }

  const effects = [
    m.team_settings_leave_effect_access({ org: orgName }),
    m.team_settings_leave_effect_archive({ org: orgName }),
    m.team_settings_leave_effect_rejoin({ org: orgName }),
  ];
  return (
    <Dialog
      actions={[
        {
          label: m.settings_profile_cancel(),
          hierarchy: "secondary-gray",
          onPress: onClose,
        },
        {
          label: m.team_settings_leave_button(),
          hierarchy: "destructive",
          disabled: pending,
          onPress: () => void leave(),
        },
      ]}
      description={m.team_settings_leave_body({ org: orgName })}
      isDismissable={!pending}
      isOpen
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      title={m.team_settings_leave_title()}
    >
      <div className="flex flex-col gap-md">
        <ul className="m-0 flex list-none flex-col gap-sm rounded-xl border-[0.5px] border-primary bg-main-panel-item-bg px-lg py-md">
          {effects.map((effect) => (
            <li key={effect} className="flex gap-sm text-sm text-secondary">
              <span
                aria-hidden="true"
                className="mt-2 size-1 shrink-0 rounded-full bg-fg-quaternary"
              />
              <span className="min-w-0">{effect}</span>
            </li>
          ))}
        </ul>
        {error ? (
          <p className="m-0 text-sm text-error-primary" role="alert">
            {error}
          </p>
        ) : null}
      </div>
    </Dialog>
  );
}
