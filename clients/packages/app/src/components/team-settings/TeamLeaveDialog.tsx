import { getWorkspaceCapabilities } from "@comma/core/contract";
// Leave a Team Workspace: what leaving does, then `POST …/leave`. The General page sends the org's only owner to
// Members instead; should the server still refuse (`sole_owner_must_transfer`, or `last_owner` when ownership changed
// meanwhile), the dialog says so and leads to Members.
import { useCall } from "@comma/core-client";
import { Dialog } from "@comma/ui/components/dialog";
import { toast } from "@comma/ui/components/toast";
import { useState } from "react";
import { useSelectWorkspace, useWorkspaces } from "../activeWorkspace";
import { useCommaSettingsOverlay } from "../settingsOverlay";
import { codeOf, type TeamSettingsContext } from "./teamSettingsPrimitives";

const soleOwnerCodes = new Set(["sole_owner_must_transfer", "last_owner"]);

export function TeamLeaveDialog({
  ctx,
  orgName,
  onClose,
  onOpenMembers,
}: {
  ctx: TeamSettingsContext;
  orgName: string;
  onClose: () => void;
  onOpenMembers: () => void;
}) {
  const { m } = ctx;
  const call = useCall();
  const workspaces = useWorkspaces();
  const select = useSelectWorkspace();
  const { closeSettings } = useCommaSettingsOverlay();
  const [blocked, setBlocked] = useState(false);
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
      if (soleOwnerCodes.has(codeOf(failure) ?? "")) setBlocked(true);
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

  return (
    <Dialog
      actions={[
        {
          label: m.team_settings_leave_stay(),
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
      {error ? (
        <p className="m-0 text-sm text-error-primary" role="alert">
          {error}
        </p>
      ) : null}
    </Dialog>
  );
}
