import type { ChatMessage, ChatTurnFailure } from "@comma/core/chat";
import type { StationRuntimeUpdate } from "@comma/core/contract";
import { useCommaMessages } from "@comma/i18n/react";
import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import { CircleXIcon } from "@comma/ui/components/icons";
import { copyWithFeedback } from "@comma/ui/components/toast";
import { useContext, useEffect, useRef, useState } from "react";
import { copyTextToClipboard } from "../thread/inline/linkActions";
import { TaskTurnFailureContext } from "./taskRunSwitch";

const CLAUDE_UPDATE_COMMAND = "claude update";
const CLAUDE_CODE_VERSION_TOO_OLD = "claude_code_version_too_old";
// Bounded status checks after an explicit user click (at most 1 active update per click, 5 min cap).
const UPDATE_POLL_INTERVAL_MS = 2_000;
const UPDATE_POLL_MAX_ATTEMPTS = 150;
const UPDATE_POLL_MAX_CONSECUTIVE_ERRORS = 3;

const SWITCHABLE_REASONS = new Set<ChatTurnFailure["reason"]>([
  "failed",
  "auth",
  "rate_limit",
  "other",
]);

type UpdatePhase =
  | { status: "idle" }
  | { status: "updating"; progress?: string | undefined; percent?: number | undefined }
  | { status: "done"; version?: string | undefined }
  | { status: "failed"; message: string };

function failureTitle(
  messages: ReturnType<typeof useCommaMessages>,
  failure: ChatTurnFailure
): string {
  if (failure.code === CLAUDE_CODE_VERSION_TOO_OLD) {
    return messages.task_turn_failed_claude_outdated_title();
  }
  switch (failure.reason) {
    case "auth":
      return messages.task_turn_failed_auth_title();
    case "rate_limit":
      return messages.task_turn_failed_rate_limit_title();
    case "oom":
      return messages.task_turn_failed_oom_title();
    case "exited":
      return messages.task_turn_failed_exited_title();
    case "no_result":
      return messages.task_turn_failed_no_result_title();
    default:
      return messages.task_turn_failed_title();
  }
}

function errorMessageOf(error: unknown, fallback: string): string {
  if (
    error &&
    typeof error === "object" &&
    "message" in error &&
    typeof (error as { message?: unknown }).message === "string"
  ) {
    const trimmed = (error as { message: string }).message.trim();
    if (trimmed !== "") return trimmed;
  }
  return fallback;
}

/**
 * A Task's station turn that failed, rendered in the shared `.comma-chat-notice-card`
 * frame instead of an ordinary assistant text bubble. While this failure still stands
 * (no model switch or newer Worker reply since), offers recovery actions such as
 * updating Claude Code directly on the station (falling back to copying `claude update`)
 * or switching the Task's model.
 */
export function TaskTurnFailedCard({ message }: { message: ChatMessage }) {
  const messages = useCommaMessages();
  const failure = message.turnFailed;
  const context = useContext(TaskTurnFailureContext);
  const [copied, setCopied] = useState(false);
  const [updatePhase, setUpdatePhase] = useState<UpdatePhase>({ status: "idle" });
  const copiedTimerRef = useRef<CancelUiTimer | undefined>(undefined);
  const pollTimerRef = useRef<CancelUiTimer | undefined>(undefined);
  const mountedRef = useRef(true);

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
      copiedTimerRef.current?.();
      pollTimerRef.current?.();
    };
  }, []);

  if (!failure) return null;

  const standing = context?.failedMessageId === message.messageId;
  const claudeOutdated = failure.code === CLAUDE_CODE_VERSION_TOO_OLD;
  const canUpdateInApp =
    standing && claudeOutdated && context?.updateRuntime !== undefined;
  const canSwitch =
    standing &&
    context?.openSwitch !== undefined &&
    (claudeOutdated || SWITCHABLE_REASONS.has(failure.reason));
  // When in-app update is unavailable (e.g. sandbox) or fails, reveal the copy fallback.
  const showCopyUpdate =
    standing && claudeOutdated && (!canUpdateInApp || updatePhase.status === "failed");
  const showUpdateButton = canUpdateInApp && updatePhase.status !== "done";
  const hasActions = showUpdateButton || showCopyUpdate || canSwitch;
  const detail =
    failure.error ||
    (failure.reason === "no_result"
      ? messages.task_turn_failed_no_result_detail()
      : "");

  const applyUpdateItem = (
    station: string,
    item: StationRuntimeUpdate | null,
    attempt: number
  ) => {
    if (!mountedRef.current) return;
    if (!item) {
      setUpdatePhase({ status: "done" });
      return;
    }
    if (item.state === "failed") {
      setUpdatePhase({
        status: "failed",
        message: item.message?.trim() || messages.task_turn_failed_update_failed(),
      });
      return;
    }
    if (item.state === "idle") {
      setUpdatePhase({ status: "done", version: item.version });
      return;
    }
    setUpdatePhase({
      status: "updating",
      progress: item.progress,
      percent: item.percent,
    });
    if (attempt >= UPDATE_POLL_MAX_ATTEMPTS || !context?.readRuntimeUpdate) {
      setUpdatePhase({
        status: "failed",
        message: messages.task_turn_failed_update_failed(),
      });
      return;
    }
    schedulePoll(station, attempt + 1, 0);
  };

  const schedulePoll = (
    station: string,
    attempt: number,
    consecutiveErrors: number
  ) => {
    pollTimerRef.current?.();
    pollTimerRef.current = uiClock.after(UPDATE_POLL_INTERVAL_MS, () => {
      pollTimerRef.current = undefined;
      if (!mountedRef.current || !context?.readRuntimeUpdate) return;
      context.readRuntimeUpdate(station, "claude").then(
        (result) => applyUpdateItem(result.station, result.item, attempt),
        (error: unknown) => {
          if (!mountedRef.current) return;
          if (consecutiveErrors + 1 < UPDATE_POLL_MAX_CONSECUTIVE_ERRORS) {
            schedulePoll(station, attempt + 1, consecutiveErrors + 1);
            return;
          }
          setUpdatePhase({
            status: "failed",
            message: errorMessageOf(error, messages.task_turn_failed_update_failed()),
          });
        }
      );
    });
  };

  const handleUpdateClaude = async () => {
    if (!context?.updateRuntime || updatePhase.status === "updating") return;
    pollTimerRef.current?.();
    setUpdatePhase({ status: "updating" });
    try {
      const result = await context.updateRuntime("claude");
      applyUpdateItem(result.station, result.item, 0);
    } catch (error) {
      if (!mountedRef.current) return;
      setUpdatePhase({
        status: "failed",
        message: errorMessageOf(error, messages.task_turn_failed_update_failed()),
      });
    }
  };

  const handleCopyUpdate = async () => {
    const ok = await copyWithFeedback(
      () => copyTextToClipboard(CLAUDE_UPDATE_COMMAND),
      messages,
      {
        copied: messages.task_turn_failed_copied_command_title(),
        copiedDetail: messages.task_turn_failed_copied_command_detail(),
      }
    );
    if (!ok) return;
    setCopied(true);
    copiedTimerRef.current?.();
    copiedTimerRef.current = uiClock.after(800, () => {
      setCopied(false);
      copiedTimerRef.current = undefined;
    });
  };

  const updateButtonLabel =
    updatePhase.status === "updating"
      ? updatePhase.percent !== undefined
        ? messages.task_turn_failed_updating_claude_percent({
            percent: String(Math.round(updatePhase.percent)),
          })
        : updatePhase.progress?.trim() || messages.task_turn_failed_updating_claude()
      : messages.task_turn_failed_update_claude();

  return (
    <div
      className="comma-chat-notice-card comma-task-turn-failed"
      data-error-code={failure.code}
      data-message-id={message.messageId}
      data-reason={failure.reason}
      data-standing={standing ? "true" : "false"}
      data-testid="task-turn-failed"
      role={standing ? "alert" : undefined}
    >
      <CircleXIcon aria-hidden className="comma-chat-notice-card-icon" />
      <div className="comma-chat-notice-card-content">
        <span className="comma-chat-notice-card-copy">
          {failureTitle(messages, failure)}
        </span>
        {detail ? (
          <span className="comma-chat-notice-card-detail">{detail}</span>
        ) : null}
        {updatePhase.status === "done" ? (
          <output className="text-pretty text-xs text-success-primary">
            {updatePhase.version
              ? messages.task_turn_failed_updated_claude_version({
                  version: updatePhase.version,
                })
              : messages.task_turn_failed_updated_claude()}
          </output>
        ) : null}
        {updatePhase.status === "failed" ? (
          <p className="text-pretty text-xs text-error-primary" role="alert">
            {updatePhase.message}
          </p>
        ) : null}
        {hasActions ? (
          <div className="comma-chat-notice-card-actions">
            <div className="comma-chat-notice-card-actions-group">
              {showUpdateButton ? (
                <button
                  className="comma-chat-notice-card-action"
                  disabled={updatePhase.status === "updating"}
                  onClick={() => void handleUpdateClaude()}
                  type="button"
                >
                  {updateButtonLabel}
                </button>
              ) : null}
              {showCopyUpdate ? (
                <button
                  className="comma-chat-notice-card-action"
                  onClick={() => void handleCopyUpdate()}
                  type="button"
                >
                  {copied
                    ? messages.chat_copied()
                    : messages.task_turn_failed_copy_update()}
                </button>
              ) : null}
              {canSwitch ? (
                <button
                  className="comma-chat-notice-card-action"
                  onClick={context.openSwitch}
                  type="button"
                >
                  {messages.task_run_switch()}
                </button>
              ) : null}
            </div>
          </div>
        ) : null}
      </div>
    </div>
  );
}
