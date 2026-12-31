import { messages } from "@comma/i18n";
import { toast } from "@comma/ui/components/toast";
import { useEffect, useRef } from "react";
import { useOnboardingOpen } from "../onboarding/onboardingPresence";
import type { WorkspaceChatState } from "./useWorkspaceChat";

export type HomeSendError = "home_no_workspace" | "chat_unavailable";

export function HomeResolutionFeedback({
  onRetry,
  pendingError,
  workspaceState,
}: {
  onRetry: () => unknown;
  pendingError: HomeSendError | undefined;
  workspaceState: WorkspaceChatState;
}) {
  // Workspace feedback already owns the recovery action. Do not cover it with
  // a second toast for the same failed startup send.
  const sendError =
    workspaceState.status === "loading" || workspaceState.status === "ready"
      ? pendingError
      : undefined;
  useEffect(() => {
    if (!sendError) return undefined;
    const id = toast(
      () =>
        sendError === "home_no_workspace"
          ? messages.home_no_workspace()
          : messages.chat_unavailable(),
      {
        intent: "error",
        duration: Number.POSITIVE_INFINITY,
        testId: "home-pending-error",
      }
    );
    return () => {
      toast.dismiss(id);
    };
  }, [sendError]);
  return <WorkspaceResolutionFeedback onRetry={onRetry} state={workspaceState} />;
}

function WorkspaceResolutionFeedback({
  onRetry,
  state,
}: {
  onRetry: () => unknown;
  state: WorkspaceChatState;
}) {
  const status = state.status;
  // The first-launch onboarding covers Home and reports workspace preparation
  // itself. This feedback waits for it to close, then shows what still applies.
  const onboardingOpen = useOnboardingOpen();
  const heldBack = useRef(onboardingOpen);

  useEffect(() => {
    if (onboardingOpen) {
      heldBack.current = true;
      return undefined;
    }
    if (heldBack.current) {
      heldBack.current = false;
      // Home's few automatic retries may have run out under a long
      // onboarding while the workspace was still being prepared: ask again
      // once, so the composer the onboarding hands over can send.
      if (status === "provisioning" || status === "error") {
        onRetry();
        return undefined;
      }
    }
    if (status === "unauthorized") {
      const id = toast(() => messages.chat_unauthorized(), {
        intent: "error",
        duration: Number.POSITIVE_INFINITY,
        testId: "workspace-resolution",
      });
      return () => {
        toast.dismiss(id);
      };
    }
    if (status !== "provisioning" && status !== "error" && status !== "hidden")
      return undefined;
    const id = toast(
      () =>
        status === "provisioning"
          ? messages.home_workspace_preparing()
          : status === "error"
            ? messages.chat_unavailable()
            : messages.home_no_workspace(),
      {
        intent: status === "provisioning" ? "info" : "error",
        actions: [{ label: () => messages.common_retry(), onPress: onRetry }],
        testId: "workspace-resolution",
      }
    );
    return () => {
      toast.dismiss(id);
    };
  }, [onRetry, onboardingOpen, status]);

  return null;
}
