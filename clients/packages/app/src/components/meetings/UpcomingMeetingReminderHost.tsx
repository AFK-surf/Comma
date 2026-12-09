import { useCallback, useMemo } from "react";
import type { PersonalMeetingItem, UpcomingMeetingItem } from "@comma/core/contract";
import { useCommaMessages } from "@comma/i18n/react";
import { toast } from "@comma/ui/components/toast";
import { useRouter } from "@tanstack/react-router";
import { openNativePlatformExternalUrl } from "../../nativePlatformActions";
import { openTaskTarget } from "../tasks/openTaskTarget";
import { useMeetingRecorder } from "../useMeetingRecorder";
import { usePersonalMeetings } from "./usePersonalMeetings";
import {
  filterUpcomingMeetingsForReminder,
  findActiveBotForUpcomingMeeting,
  findDueUpcomingMeetingForLocalRecording,
  useUpcomingMeetings,
} from "./useUpcomingMeetings";
import {
  UpcomingMeetingReminderCard,
  type UpcomingMeetingLocalRecording,
} from "./UpcomingMeetingReminderCard";

/**
 * Unified floating meeting reminder host. Surfaces due calendar meetings with
 * one-click join, cloud meeting bot dispatch/live status, and local recorder
 * capture/live controls in one calm surface without stacking duplicate cards.
 */
export function UpcomingMeetingReminderHost() {
  const m = useCommaMessages();
  const router = useRouter({ warn: false });
  const upcoming = useUpcomingMeetings();
  const {
    state: recorderState,
    action: recorderAction,
    startManual: startManualRecording,
  } = useMeetingRecorder();

  const localActive =
    recorderState.phase === "recording" || recorderState.phase === "paused";
  const localIssue = localActive
    ? (recorderState.capture.reason ?? recorderState.error)
    : undefined;
  const localHasWarning =
    localActive &&
    (recorderState.capture.permission === "suspected_denied" ||
      recorderState.capture.microphone === "unavailable" ||
      Boolean(localIssue));
  const yieldStartedToLocalRecorder = localActive && localHasWarning;

  const visibleMeetings = useMemo(
    () =>
      filterUpcomingMeetingsForReminder(
        upcoming.dueMeetings,
        upcoming.nowMs,
        yieldStartedToLocalRecorder
      ),
    [upcoming.dueMeetings, upcoming.nowMs, yieldStartedToLocalRecorder]
  );

  const personalMeetings = usePersonalMeetings({
    enabled: visibleMeetings.length > 0,
  });

  const activeBotForMeeting = useCallback(
    (meeting: UpcomingMeetingItem) =>
      personalMeetings.supported
        ? findActiveBotForUpcomingMeeting(meeting, personalMeetings.meetings)
        : null,
    [personalMeetings.meetings, personalMeetings.supported]
  );

  const handleJoinMeeting = useCallback((meeting: UpcomingMeetingItem) => {
    const url = meeting.meetingUrl ?? meeting.htmlLink;
    if (!url) return;
    void openNativePlatformExternalUrl(url);
  }, []);

  const handleSendBot = useCallback(
    async (meeting: UpcomingMeetingItem) => {
      if (!meeting.meetingUrl) return;
      try {
        if (personalMeetings.settings && !personalMeetings.settings.enabled) {
          await personalMeetings.updateSettings({
            enabled: true,
            revision: personalMeetings.settings.revision,
          });
        }
        const joined = await personalMeetings.join({
          meetUrl: meeting.meetingUrl,
          title: meeting.title,
        });
        const shownBotName =
          joined.botName ?? personalMeetings.settings?.effectiveBotName ?? "Comma";
        toast.success(m.personal_meeting_bot_joined_toast({ botName: shownBotName }), {
          id: `personal-meeting-joined-${joined.meetingId}`,
          ...(joined.conversationId &&
          personalMeetings.workspaceId &&
          personalMeetings.groupId &&
          router
            ? {
                action: {
                  label: m.personal_meeting_bot_view_task(),
                  onClick: () =>
                    void router.navigate(
                      openTaskTarget({
                        workspaceId: personalMeetings.workspaceId!,
                        groupId: personalMeetings.groupId!,
                        conversationId: joined.conversationId!,
                      })
                    ),
                },
              }
            : {}),
        });
      } catch (failure) {
        const code = (failure as { code?: unknown } | null)?.code;
        const status = (failure as { status?: unknown } | null)?.status;
        if (code === "personal_meeting_concurrency_limit" || status === 429) {
          toast.error(m.personal_meeting_bot_join_limit(), {
            id: "upcoming-meeting-bot-join",
          });
        } else if (code === "personal_meeting_bot_disabled") {
          toast.error(m.personal_meeting_bot_join_disabled(), {
            id: "upcoming-meeting-bot-join",
          });
        } else {
          toast.error(m.personal_meeting_bot_join_failed(), {
            id: "upcoming-meeting-bot-join",
          });
        }
      }
    },
    [m, personalMeetings, router]
  );

  const handleLeaveBot = useCallback(
    async (meetingId: string) => {
      try {
        await personalMeetings.leave(meetingId);
      } catch {
        toast.error(m.personal_meeting_bot_leave_failed(), {
          id: "upcoming-meeting-bot-leave",
        });
      }
    },
    [m, personalMeetings]
  );

  const handleViewBotTask = useCallback(
    (bot: PersonalMeetingItem) => {
      if (
        !bot.conversationId ||
        !personalMeetings.workspaceId ||
        !personalMeetings.groupId ||
        !router
      ) {
        return;
      }
      void router.navigate(
        openTaskTarget({
          workspaceId: personalMeetings.workspaceId,
          groupId: personalMeetings.groupId,
          conversationId: bot.conversationId,
        })
      );
    },
    [personalMeetings.groupId, personalMeetings.workspaceId, router]
  );

  const canStartLocal =
    !localActive &&
    recorderState.capture.available &&
    (recorderState.phase === "idle" || recorderState.phase === "error") &&
    recorderState.capture.status !== "recording" &&
    recorderState.capture.status !== "paused" &&
    recorderState.capture.status !== "finalizing";

  const handleStartLocalRecording = useCallback(
    (meeting: UpcomingMeetingItem) => {
      void startManualRecording({
        manualOnly: true,
        occurrenceKey: meeting.occurrenceKey,
      });
    },
    [startManualRecording]
  );

  const localRecordingOwner = useMemo(
    () =>
      localActive && !localHasWarning
        ? findDueUpcomingMeetingForLocalRecording(visibleMeetings, recorderState)
        : null,
    [localActive, localHasWarning, recorderState, visibleMeetings]
  );

  const localRecordingControls: UpcomingMeetingLocalRecording | null = useMemo(
    () =>
      localRecordingOwner
        ? {
            phase: recorderState.phase === "paused" ? "paused" : "recording",
            level: recorderState.capture.level,
            durationMs: recorderState.capture.durationMs,
            onPause: () => recorderAction("pause"),
            onResume: () => recorderAction("resume"),
            onStop: () => recorderAction("stop"),
          }
        : null,
    [
      localRecordingOwner,
      recorderAction,
      recorderState.capture.durationMs,
      recorderState.capture.level,
      recorderState.phase,
    ]
  );

  const localRecordingForMeeting = useCallback(
    (meeting: UpcomingMeetingItem) =>
      localRecordingOwner &&
      localRecordingControls &&
      meeting.occurrenceKey === localRecordingOwner.occurrenceKey
        ? localRecordingControls
        : null,
    [localRecordingControls, localRecordingOwner]
  );

  if (visibleMeetings.length === 0) return null;

  return (
    <div
      className="comma-upcoming-meeting-host"
      data-slot="upcoming-meeting-reminder-host"
    >
      <UpcomingMeetingReminderCard
        meetings={visibleMeetings}
        nowMs={upcoming.nowMs}
        botSupported={personalMeetings.supported}
        activeBotForMeeting={activeBotForMeeting}
        localRecordingForMeeting={localRecordingForMeeting}
        canRecordLocally={canStartLocal}
        onJoinMeeting={handleJoinMeeting}
        onDismiss={(meeting) => void upcoming.dismiss(meeting.occurrenceKey)}
        {...(localActive ? {} : { onSendBot: handleSendBot })}
        onLeaveBot={handleLeaveBot}
        onViewBotTask={handleViewBotTask}
        {...(canStartLocal ? { onStartLocalRecording: handleStartLocalRecording } : {})}
      />
    </div>
  );
}
