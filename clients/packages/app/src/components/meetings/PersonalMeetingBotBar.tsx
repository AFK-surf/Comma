import { useEffect, useRef, useState } from "react";
import type { PersonalMeetingItem } from "@comma/core/contract";
import { useCommaMessages } from "@comma/i18n/react";
import { uiClock } from "@comma/ui/clock";
import { Button } from "@comma/ui/components/Button";
import { CommaMark } from "@comma/ui/components/login/BrandMarks";
import {
  ArrowUpRightIcon,
  ExclamationTriangleIcon,
  MicrophoneIcon,
  ReloadIcon,
  StopIcon,
  XIcon,
} from "@comma/ui/components/icons";
import { GoogleMeetAppTileLogo } from "@comma/ui/components/provider-brand-logos";
import { toast } from "@comma/ui/components/toast";

const SLOW_JOIN_HINT_SECONDS = 45;

export interface PersonalMeetingBotBarProps {
  meeting: PersonalMeetingItem;
  connectionStale?: boolean;
  onViewTask?: () => void;
  onLeave: () => Promise<unknown>;
  onRetry?: () => Promise<unknown>;
  onRecordLocally?: () => void;
  onDismiss?: () => void;
}

function statusLabel(status: string, m: ReturnType<typeof useCommaMessages>): string {
  switch (status) {
    case "waiting_room":
      return m.personal_meeting_bot_status_waiting_room();
    case "in_meeting":
      return m.personal_meeting_bot_status_in_meeting();
    case "leaving":
      return m.personal_meeting_bot_status_leaving();
    case "failed":
      return m.personal_meeting_bot_status_failed();
    default:
      return m.personal_meeting_bot_status_joining();
  }
}

function formatElapsed(seconds: number): string {
  const safe = Math.max(0, Math.floor(seconds));
  const mins = Math.floor(safe / 60);
  const secs = safe % 60;
  return `${mins}:${secs.toString().padStart(2, "0")}`;
}

function formatFailureReason(
  meeting: PersonalMeetingItem,
  m: ReturnType<typeof useCommaMessages>
): string {
  const code = (meeting.reasonCode ?? meeting.errorReason ?? "").trim();
  const normalized = code.toLowerCase();

  switch (normalized) {
    case "admission_denied":
      return m.personal_meeting_bot_failed_admission_denied();
    case "admission_timeout":
      return m.personal_meeting_bot_failed_admission_timeout();
    case "meeting_full":
      return m.personal_meeting_bot_failed_meeting_full();
    case "removed_from_meeting":
      return m.personal_meeting_bot_failed_removed();
    case "google_login_required":
      return m.personal_meeting_bot_failed_login_required();
    case "runtime_lost":
      return m.personal_meeting_bot_failed_runtime_lost();
    case "meet-rejected":
      return m.personal_meeting_bot_failed_guest_rejected();
    case "timeout":
      return m.personal_meeting_bot_failed_timeout();
    case "token_factory_unreachable":
    case "busy":
    case "runtime_busy":
      return m.personal_meeting_bot_failed_service_unreachable();
    default: {
      const raw = meeting.errorReason?.trim();
      // Only show human prose (contains whitespace); map unmapped codes to generic copy.
      return raw && /\s/.test(raw) ? raw : m.personal_meeting_bot_failed_generic();
    }
  }
}

function parseStartMs(startedAt: string | null): number | null {
  if (!startedAt) return null;
  const ms = Date.parse(startedAt);
  return Number.isNaN(ms) ? null : ms;
}

/**
 * Floating status card for a personal cloud meeting bot. It shares the width
 * and surface of MeetingRecordingBlock (Figma 1457:17693) while keeping its
 * action buttons equal-width and surfacing elapsed wait time and worst-case
 * recovery controls (retry / local recording fallback) when join fails.
 */
export function PersonalMeetingBotBar({
  meeting,
  connectionStale = false,
  onViewTask,
  onLeave,
  onRetry,
  onRecordLocally,
  onDismiss,
}: PersonalMeetingBotBarProps) {
  const m = useCommaMessages();
  const [leaving, setLeaving] = useState(false);
  const [retrying, setRetrying] = useState(false);
  const fallbackStartRef = useRef<{ id: string; ms: number }>({
    id: meeting.meetingId,
    ms: uiClock.now(),
  });
  if (fallbackStartRef.current.id !== meeting.meetingId) {
    fallbackStartRef.current = { id: meeting.meetingId, ms: uiClock.now() };
  }

  const isFailed = meeting.status === "failed";
  const waitingRoom = meeting.status === "waiting_room";
  const showElapsed = meeting.status === "joining" || waitingRoom;
  const startMs = parseStartMs(meeting.startedAt) ?? fallbackStartRef.current.ms;
  const [nowMs, setNowMs] = useState(() => uiClock.now());

  useEffect(() => {
    if (!showElapsed) return;
    setNowMs(uiClock.now());
    return uiClock.every(1_000, () => setNowMs(uiClock.now()));
  }, [showElapsed, meeting.meetingId, meeting.startedAt]);

  const elapsedSeconds = showElapsed
    ? Math.max(0, Math.floor((nowMs - startMs) / 1_000))
    : 0;
  const label = statusLabel(meeting.status, m);
  const isLeaving = leaving || meeting.status === "leaving";
  const subtitle = meeting.title || meeting.meetCode || meeting.meetUrl || undefined;

  const handleLeave = async () => {
    if (isLeaving) return;
    setLeaving(true);
    try {
      await onLeave();
    } catch {
      toast.error(m.personal_meeting_bot_leave_failed(), {
        id: `personal-meeting-leave-${meeting.meetingId}`,
      });
    } finally {
      setLeaving(false);
    }
  };

  const handleRetry = async () => {
    if (!onRetry || retrying) return;
    setRetrying(true);
    try {
      await onRetry();
    } catch {
      toast.error(m.personal_meeting_bot_join_failed(), {
        id: `personal-meeting-retry-${meeting.meetingId}`,
      });
    } finally {
      setRetrying(false);
    }
  };

  if (isFailed) {
    const failureText = formatFailureReason(meeting, m);
    const hasTwoActions = Boolean(
      (onRetry && onRecordLocally) ||
      (onRetry && onViewTask) ||
      (onRecordLocally && onViewTask)
    );
    return (
      <div
        className="comma-recording-block"
        data-slot="personal-meeting-bot-bar"
        data-testid="personal-meeting-bot-bar"
        data-status="failed"
      >
        <div className="flex items-center gap-md" data-recorder-drag-handle>
          <span className="inline-flex size-5 shrink-0 items-center justify-center">
            <ExclamationTriangleIcon className="size-4 text-error-primary" />
          </span>
          <span className="min-w-0 flex-1 truncate text-mini font-medium text-error-primary">
            {label}
          </span>
          {onDismiss && (
            <Button
              size="xs"
              hierarchy="tertiary-gray"
              iconOnly
              iconLeading={<XIcon />}
              className="size-6 shrink-0 rounded-sm [&_.comma-icon-slot]:size-3.5"
              aria-label={m.personal_meeting_bot_dismiss_action()}
              onPress={onDismiss}
            />
          )}
        </div>
        {subtitle && (
          <p
            className="flex h-6 min-w-0 items-center gap-md text-sm text-primary"
            title={subtitle}
            data-slot="personal-meeting-bot-title"
          >
            <span className="inline-flex size-5 shrink-0 items-center justify-center">
              <GoogleMeetAppTileLogo className="size-4" />
            </span>
            <span className="truncate">{subtitle}</span>
          </p>
        )}
        <p
          className="line-clamp-2 text-xs leading-snug text-secondary"
          data-slot="personal-meeting-bot-error"
          role="alert"
        >
          {failureText}
        </p>
        {(onRetry || onRecordLocally || onViewTask) && (
          <div className={hasTwoActions ? "grid grid-cols-2 gap-sm" : "flex"}>
            {onRetry && onRecordLocally ? (
              <>
                <Button
                  size="xs"
                  hierarchy="secondary-gray"
                  className="h-7 min-w-0 rounded-sm px-sm text-xs [&_.comma-icon-slot]:size-3.5"
                  iconLeading={<ReloadIcon />}
                  isDisabled={retrying}
                  isPending={retrying}
                  onPress={() => void handleRetry()}
                >
                  {m.personal_meeting_bot_retry_action()}
                </Button>
                <Button
                  size="xs"
                  hierarchy="primary"
                  className="h-7 min-w-0 rounded-sm px-sm text-xs [&_.comma-icon-slot]:size-3.5"
                  iconLeading={<MicrophoneIcon />}
                  isDisabled={retrying}
                  onPress={onRecordLocally}
                >
                  {m.personal_meeting_bot_record_locally_action()}
                </Button>
              </>
            ) : onRetry && onViewTask ? (
              <>
                <Button
                  size="xs"
                  hierarchy="secondary-gray"
                  className="h-7 min-w-0 rounded-sm px-sm text-xs [&_.comma-icon-slot]:size-3.5"
                  iconLeading={<ArrowUpRightIcon />}
                  onPress={onViewTask}
                >
                  {m.personal_meeting_bot_view_task()}
                </Button>
                <Button
                  size="xs"
                  hierarchy="primary"
                  className="h-7 min-w-0 rounded-sm px-sm text-xs [&_.comma-icon-slot]:size-3.5"
                  iconLeading={<ReloadIcon />}
                  isDisabled={retrying}
                  isPending={retrying}
                  onPress={() => void handleRetry()}
                >
                  {m.personal_meeting_bot_retry_action()}
                </Button>
              </>
            ) : onRecordLocally && onViewTask ? (
              <>
                <Button
                  size="xs"
                  hierarchy="secondary-gray"
                  className="h-7 min-w-0 rounded-sm px-sm text-xs [&_.comma-icon-slot]:size-3.5"
                  iconLeading={<ArrowUpRightIcon />}
                  onPress={onViewTask}
                >
                  {m.personal_meeting_bot_view_task()}
                </Button>
                <Button
                  size="xs"
                  hierarchy="primary"
                  className="h-7 min-w-0 rounded-sm px-sm text-xs [&_.comma-icon-slot]:size-3.5"
                  iconLeading={<MicrophoneIcon />}
                  onPress={onRecordLocally}
                >
                  {m.personal_meeting_bot_record_locally_action()}
                </Button>
              </>
            ) : onRetry ? (
              <Button
                size="xs"
                hierarchy="primary"
                className="h-7 min-w-0 flex-1 rounded-sm px-md text-xs [&_.comma-icon-slot]:size-3.5"
                iconLeading={<ReloadIcon />}
                isDisabled={retrying}
                isPending={retrying}
                onPress={() => void handleRetry()}
              >
                {m.personal_meeting_bot_retry_action()}
              </Button>
            ) : onRecordLocally ? (
              <Button
                size="xs"
                hierarchy="primary"
                className="h-7 min-w-0 flex-1 rounded-sm px-md text-xs [&_.comma-icon-slot]:size-3.5"
                iconLeading={<MicrophoneIcon />}
                onPress={onRecordLocally}
              >
                {m.personal_meeting_bot_record_locally_action()}
              </Button>
            ) : onViewTask ? (
              <Button
                size="xs"
                hierarchy="secondary-gray"
                className="h-7 min-w-0 flex-1 rounded-sm px-md text-xs [&_.comma-icon-slot]:size-3.5"
                iconLeading={<ArrowUpRightIcon />}
                onPress={onViewTask}
              >
                {m.personal_meeting_bot_view_task()}
              </Button>
            ) : null}
          </div>
        )}
      </div>
    );
  }

  const slowJoinHint =
    !connectionStale &&
    meeting.status === "joining" &&
    elapsedSeconds >= SLOW_JOIN_HINT_SECONDS;

  return (
    <div
      className="comma-recording-block"
      data-slot="personal-meeting-bot-bar"
      data-testid="personal-meeting-bot-bar"
      data-status={meeting.status}
      data-waiting={waitingRoom || undefined}
    >
      <div className="flex items-center gap-md" data-recorder-drag-handle>
        <CommaMark
          className="size-5 shrink-0 text-primary"
          viewBox="3.75 4.44 40.56 40.56"
        />
        <span
          className={
            waitingRoom
              ? "min-w-0 flex-1 truncate text-mini text-tertiary"
              : "min-w-0 flex-1 truncate text-mini comma-shiny-text"
          }
        >
          {label}
        </span>
        {showElapsed && (
          <span
            className="shrink-0 text-xs tabular-nums text-tertiary"
            data-slot="personal-meeting-bot-elapsed"
          >
            {formatElapsed(elapsedSeconds)}
          </span>
        )}
      </div>
      {subtitle && (
        <p
          className="flex h-6 min-w-0 items-center gap-md text-sm text-primary"
          title={subtitle}
          data-slot="personal-meeting-bot-title"
        >
          <span className="inline-flex size-5 shrink-0 items-center justify-center">
            <GoogleMeetAppTileLogo className="size-4" />
          </span>
          <span className="truncate">{subtitle}</span>
        </p>
      )}
      {connectionStale ? (
        <p
          className="text-xs leading-snug text-fg-warning-secondary"
          data-slot="personal-meeting-bot-hint"
        >
          {m.personal_meeting_bot_sync_retrying()}
        </p>
      ) : slowJoinHint ? (
        <p
          className="text-xs leading-snug text-tertiary"
          data-slot="personal-meeting-bot-hint"
        >
          {m.personal_meeting_bot_joining_slow_hint()}
        </p>
      ) : null}
      <div className={onViewTask ? "grid grid-cols-2 gap-sm" : "flex"}>
        {onViewTask && (
          <Button
            size="xs"
            hierarchy="secondary-gray"
            className="h-7 min-w-0 rounded-sm px-md text-xs [&_.comma-icon-slot]:size-3.5"
            iconLeading={<ArrowUpRightIcon />}
            onPress={onViewTask}
          >
            {m.personal_meeting_bot_view_task()}
          </Button>
        )}
        <Button
          size="xs"
          hierarchy="destructive"
          className="h-7 min-w-0 flex-1 rounded-sm px-md text-xs [&_.comma-icon-slot]:size-3"
          iconLeading={<StopIcon />}
          isDisabled={isLeaving}
          isPending={isLeaving}
          onPress={() => void handleLeave()}
        >
          {m.personal_meeting_bot_leave_action()}
        </Button>
      </div>
    </div>
  );
}
