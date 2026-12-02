import { useCall } from "@comma/core-client";
import { getWorkspaceCapabilities, type WorkspaceSummary } from "@comma/core/contract";
import { useCommaMessages } from "@comma/i18n/react";
import { Dialog } from "@comma/ui/components/dialog";
import { toast } from "@comma/ui/components/toast";
import { useState } from "react";
import { useWorkspaces } from "./activeWorkspace";

/**
 * The team workspace the app worked in left the account (the person left the organization or was removed). The core
 * then resolves no workspace (`lost`) instead of the person's own, so nothing meant for the organization goes there.
 * The app says so and stays so until the person chooses their own workspace here.
 */
export function LostWorkspaceDialog() {
  const value = useWorkspaces();
  const lost = value?.status === "ready" ? value.lost : undefined;
  if (!lost) return null;
  return (
    <LostWorkspaceNotice
      key={lost.id}
      lost={lost}
      workspaces={value?.workspaces ?? []}
    />
  );
}

/** The workspace offered instead: the person's own, else the first the account still has. */
export function lostWorkspaceReplacement(
  workspaces: readonly WorkspaceSummary[]
): WorkspaceSummary | undefined {
  return (
    workspaces.find((w) =>
      getWorkspaceCapabilities(w).has("preferredRecoveryWorkspace")
    ) ?? workspaces[0]
  );
}

function LostWorkspaceNotice({
  lost,
  workspaces,
}: {
  lost: WorkspaceSummary;
  workspaces: readonly WorkspaceSummary[];
}) {
  const m = useCommaMessages();
  const call = useCall();
  const [pending, setPending] = useState(false);
  // With no workspace to offer, the notice still lets the person close it instead of trapping them.
  const [closed, setClosed] = useState(false);
  const replacement = lostWorkspaceReplacement(workspaces);
  const switchTo = () => {
    if (!replacement) return;
    setPending(true);
    call("workspace.select", { workspace: replacement.id })
      .catch(() => toast.error(m.workspace_lost_switch_failed()))
      .finally(() => setPending(false));
  };
  if (closed) return null;
  return (
    <Dialog
      isOpen
      isDismissable={false}
      title={m.workspace_lost_title()}
      description={m.workspace_lost_body({ orgName: lost.orgName || lost.name })}
      actions={
        replacement
          ? [
              {
                label: !getWorkspaceCapabilities(replacement).has(
                  "preferredRecoveryWorkspace"
                )
                  ? m.workspace_switch_to({
                      name: replacement.orgName || replacement.name,
                    })
                  : m.workspace_lost_switch_personal(),
                hierarchy: "primary",
                disabled: pending,
                onPress: switchTo,
              },
            ]
          : [
              {
                label: m.workspace_lost_close(),
                hierarchy: "secondary-gray",
                onPress: () => setClosed(true),
              },
            ]
      }
    />
  );
}
