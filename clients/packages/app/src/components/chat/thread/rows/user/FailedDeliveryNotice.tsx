import { useCommaMessages } from "@comma/i18n/react";
import { ExclamationTriangleIcon } from "@comma/ui/components/icons";
import {
  openFundingSettings,
  openUsageBillingSettings,
} from "../../../../billing/outOfCredits";
import { useIsTeamWorkspace, useWorkspaces } from "../../../../activeWorkspace";
import type { ChatMessage } from "@comma/core/chat";

export function FailedDeliveryNotice({
  isTeamWorkspace,
  message,
  onDiscard,
  onRetry,
  workspaceId,
}: {
  isTeamWorkspace?: boolean | undefined;
  message: ChatMessage;
  onDiscard: (clientRequestId: string) => void;
  onRetry: (clientRequestId: string) => void;
  workspaceId?: string | undefined;
}) {
  const messagesApi = useCommaMessages();
  const workspaces = useWorkspaces(
    isTeamWorkspace === undefined && Boolean(workspaceId)
  )?.workspaces;
  const matchedKind = workspaceId
    ? workspaces?.find((w) => w.id === workspaceId)?.kind
    : undefined;
  const activeIsTeam = useIsTeamWorkspace(
    isTeamWorkspace === undefined && matchedKind === undefined
  );
  const team =
    isTeamWorkspace ??
    (matchedKind !== undefined ? matchedKind === "team" : activeIsTeam);
  // A send refused for Comma credits says how to add them (or view usage in a team workspace).
  const outOfCredits =
    message.failureAction === "billing" ||
    message.error === messagesApi.chat_insufficient_credits();
  // A send refused because the plan does not include the hosted model is refused again as it is: no Retry, the way
  // to another model or the person's own account instead.
  const modelRefused = message.failureAction === "model";
  return (
    <div
      className="comma-chat-notice-card comma-chat-failed-row"
      data-testid="chat-failed-row"
      role="alert"
    >
      <ExclamationTriangleIcon aria-hidden className="comma-chat-notice-card-icon" />
      <div className="comma-chat-notice-card-content">
        <span className="comma-chat-notice-card-copy">
          {message.error
            ? messagesApi.chat_send_failed_detail({ detail: message.error })
            : messagesApi.chat_failed()}
        </span>
        <div className="comma-chat-notice-card-actions">
          {/* Retry and Add credits resume the send; Discard leaves it behind,
              so it sits apart at the far end. */}
          <div className="comma-chat-notice-card-actions-group">
            {outOfCredits ? (
              <button
                className="comma-chat-notice-card-action"
                onClick={() => openUsageBillingSettings("failed_delivery")}
                type="button"
              >
                {team ? messagesApi.chat_view_usage() : messagesApi.chat_add_credits()}
              </button>
            ) : null}
            {modelRefused ? (
              <button
                className="comma-chat-notice-card-action"
                onClick={() => openFundingSettings("models")}
                type="button"
              >
                {messagesApi.settings_models_title()}
              </button>
            ) : (
              <button
                className="comma-chat-notice-card-action"
                onClick={() => onRetry(message.clientRequestId!)}
                type="button"
              >
                {messagesApi.common_retry()}
              </button>
            )}
          </div>
          <button
            className="comma-chat-notice-card-action comma-chat-notice-card-action-quiet"
            onClick={() => onDiscard(message.clientRequestId!)}
            type="button"
          >
            {messagesApi.common_discard()}
          </button>
        </div>
      </div>
    </div>
  );
}
