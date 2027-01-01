import { getWorkspaceCapabilities } from "@comma/core/contract";
import { useCallback } from "react";
import { useActiveWorkspace, useWorkspaces } from "../activeWorkspace";
import { useIsGuestSession } from "../auth-context";

/**
 * Whether the person can sign a workspace's model plans in again themselves: only in their own workspace. A Team
 * Workspace runs on the organization's models and a guest has no account to sign in with; neither is known to be
 * theirs while it is still read. Answers the workspace's id (the active one's for none), else undefined.
 */
export function usePlanSignInWorkspace(
  enabled = true
): (workspaceId?: string) => string | undefined {
  const guest = useIsGuestSession();
  const listed = useWorkspaces(enabled)?.workspaces;
  const active = useActiveWorkspace(enabled)?.workspace;
  return useCallback(
    (workspaceId) => {
      const workspace =
        !workspaceId || workspaceId === active?.id
          ? active
          : listed?.find((w) => w.id === workspaceId);
      return !guest && getWorkspaceCapabilities(workspace).has("planSignIn")
        ? workspace?.id
        : undefined;
    },
    [active, guest, listed]
  );
}
