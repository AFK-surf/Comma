import { useCall, useTopic, type ProviderWarning } from "@comma/core-client";
import { useCallback } from "react";
import { usePlanSignInWorkspace } from "./planSignIn";
import { openProviderReconnect } from "./providerReconnect";

/** One sign-out, as its own notice and the account menu's row know it. */
export type SignedOutPlan = Pick<ProviderWarning, "profileId" | "provider" | "epoch">;

/** The plan the active workspace depends on that its provider signed out, until the person signs in again. */
export function useProviderWarning(enabled = true): {
  workspace: string | undefined;
  warning: ProviderWarning | null;
  /** Closes the toast for `plan`'s sign-out; the account menu keeps leading to the sign-in. */
  dismiss: (plan: SignedOutPlan) => void;
  /** Opens `plan`'s sign-in, which answers its toast too. */
  reconnect: (plan: SignedOutPlan) => void;
} {
  const call = useCall();
  const workspace = usePlanSignInWorkspace(enabled)();
  const { value } = useTopic(
    workspace ? { topic: "providerWarning", workspace } : null
  );
  const warning = (workspace && value) || null;

  const dismiss = useCallback(
    ({ profileId, epoch }: SignedOutPlan) => {
      if (workspace)
        void call("providerWarning.dismiss", { workspace, profileId, epoch }).catch(
          () => undefined
        );
    },
    [call, workspace]
  );
  const reconnect = useCallback(
    (plan: SignedOutPlan) => {
      if (!workspace) return;
      dismiss(plan);
      openProviderReconnect({
        workspace,
        profile: plan.profileId,
        source: plan.provider,
      });
    },
    [dismiss, workspace]
  );

  return { workspace, warning, dismiss, reconnect };
}
