import { useCall } from "@comma/core-client";
import { messages } from "@comma/i18n";
import { toast } from "@comma/ui/components/toast";
import { useEffect } from "react";
import { providerSignInTitle } from "../billing/fundingStops";
import { useProviderWarning } from "./useProviderWarning";

export const PROVIDER_WARNING_TOAST_ID = "provider-sign-in";

/**
 * The window's notice that a plan was signed out, on every page: one, until it is closed or the plan signs in again.
 * Closed, it does not come back for the same sign-out (the server remembers); the account menu keeps the way back in.
 */
export function ProviderWarningToast() {
  const call = useCall();
  const { workspace, warning, dismiss, reconnect } = useProviderWarning();

  useEffect(() => {
    if (!workspace) return;
    const refresh = () =>
      void call("providerWarning.refresh", { workspace, minIntervalMs: 30_000 }).catch(
        () => undefined
      );
    window.addEventListener("focus", refresh);
    return () => window.removeEventListener("focus", refresh);
  }, [call, workspace]);

  const shown = warning && !warning.dismissed ? warning : undefined;
  const provider = shown?.provider;
  const profileId = shown?.profileId;
  const epoch = shown?.epoch;
  const account = shown?.accountLabel;
  useEffect(() => {
    if (!provider || !profileId || !epoch) return;
    const plan = { provider, profileId, epoch };
    // Its own id for each sign-out: withdrawing one never takes the next with it.
    const id = [PROVIDER_WARNING_TOAST_ID, workspace, profileId, epoch].join(":");
    let open = true;
    toast.warning(() => providerSignInTitle(provider), {
      id,
      testId: PROVIDER_WARNING_TOAST_ID,
      description: () =>
        account
          ? messages.provider_sign_in_expired_detail({ account })
          : messages.settings_providers_problem_expired_hint(),
      onClose: () => {
        if (!open) return;
        open = false;
        dismiss(plan);
      },
      actions: [
        {
          label: () => messages.settings_providers_reauth(),
          onPress: () => {
            open = false;
            toast.dismiss(id);
            reconnect(plan);
          },
        },
      ],
    });
    return () => {
      if (!open) return;
      open = false;
      toast.dismiss(id);
    };
  }, [account, dismiss, epoch, profileId, provider, reconnect, workspace]);

  return null;
}
