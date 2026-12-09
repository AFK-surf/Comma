import { useCallback, useEffect, useMemo, useState } from "react";
import type {
  MeetingRecorderValue,
  PersonalMeetingItem,
  UpcomingMeetingItem,
} from "@comma/core/contract";
import { useCall, useTopic } from "@comma/core-client";
import { uiClock } from "@comma/ui/clock";
import { useActiveWorkspace, useWorkspacePreference } from "../activeWorkspace";
import { isPersonalMeetingActive } from "./usePersonalMeetings";

/** Show reminder cards starting 15 minutes before a meeting until it ends. */
export const UPCOMING_MEETING_REMINDER_LEAD_MS = 15 * 60_000;
const COUNTDOWN_TICK_MS = 15_000;
const EMPTY_MEETINGS: UpcomingMeetingItem[] = [];
const EMPTY_DISMISSED: string[] = [];

export function isUpcomingMeetingDue(
  meeting: UpcomingMeetingItem,
  nowMs: number,
  leadMs: number = UPCOMING_MEETING_REMINDER_LEAD_MS
): boolean {
  const startMs = Date.parse(meeting.startAt);
  const endMs = Date.parse(meeting.endAt);
  if (Number.isNaN(startMs) || Number.isNaN(endMs)) return false;
  return endMs > nowMs && startMs - nowMs <= leadMs;
}

export function upcomingMeetingMatchesBot(
  meeting: UpcomingMeetingItem,
  bot: PersonalMeetingItem
): boolean {
  if (!isPersonalMeetingActive(bot)) return false;
  const code = meeting.meetCode?.toLowerCase() ?? null;
  const url = meeting.meetingUrl?.toLowerCase() ?? null;
  if (!code && !url) return false;
  if (code && bot.meetCode?.toLowerCase() === code) return true;
  if (url && bot.meetUrl?.toLowerCase() === url) return true;
  return false;
}

export function findActiveBotForUpcomingMeeting(
  meeting: UpcomingMeetingItem,
  botMeetings: readonly PersonalMeetingItem[]
): PersonalMeetingItem | null {
  return botMeetings.find((bot) => upcomingMeetingMatchesBot(meeting, bot)) ?? null;
}

/**
 * When local capture is active with a warning/permission issue that needs the
 * dedicated recovery UI on `MeetingRecordingBlock`, already-started reminders
 * yield so two recording cards never stack.
 */
export function filterUpcomingMeetingsForReminder(
  dueMeetings: readonly UpcomingMeetingItem[],
  nowMs: number,
  yieldStartedToLocalRecorder: boolean
): UpcomingMeetingItem[] {
  if (!yieldStartedToLocalRecorder) return [...dueMeetings];
  return dueMeetings.filter((meeting) => {
    const startMs = Date.parse(meeting.startAt);
    return !Number.isNaN(startMs) && startMs > nowMs;
  });
}

/**
 * Returns the due upcoming meeting currently covering an active cloud bot so
 * `MeetingRecorderHost` avoids showing a duplicate `PersonalMeetingBotBar`.
 */
export function findDueUpcomingMeetingForBot(
  dueMeetings: readonly UpcomingMeetingItem[],
  bot: PersonalMeetingItem | null | undefined,
  nowMs = 0,
  yieldStartedToLocalRecorder = false
): UpcomingMeetingItem | null {
  if (!bot || !isPersonalMeetingActive(bot)) return null;
  const visible = filterUpcomingMeetingsForReminder(
    dueMeetings,
    nowMs,
    yieldStartedToLocalRecorder
  );
  return (
    visible.find(
      (meeting) =>
        meeting.botEligible &&
        Boolean(meeting.meetingUrl) &&
        upcomingMeetingMatchesBot(meeting, bot)
    ) ?? null
  );
}

/**
 * Resolves the single due calendar meeting that owns an active local recording.
 * Ownership is carried directly on the core-owned `MeetingRecorderValue` when
 * core actually accepted a card-initiated `startManual` request — zero UI-side
 * intent caching or cross-session races.
 */
export function findDueUpcomingMeetingForLocalRecording(
  dueMeetings: readonly UpcomingMeetingItem[],
  recorderState:
    | Pick<MeetingRecorderValue, "meeting" | "occurrenceKey">
    | null
    | undefined
): UpcomingMeetingItem | null {
  const key = recorderState?.occurrenceKey;
  if (!key || recorderState.meeting?.kind !== "manual" || dueMeetings.length === 0) {
    return null;
  }
  return dueMeetings.find((meeting) => meeting.occurrenceKey === key) ?? null;
}

/**
 * Returns true when an active local recording (`recording` or `paused` without
 * permission/capture warnings) is owned by and embedded inside one of the
 * visible due upcoming meeting cards, so `MeetingRecorderHost` suppresses a
 * duplicate `MeetingRecordingBlock`.
 */
export function isLocalRecordingCoveredByReminder(
  dueMeetings: readonly UpcomingMeetingItem[],
  localActive: boolean,
  hasLocalWarning: boolean,
  recorderState:
    | Pick<MeetingRecorderValue, "meeting" | "occurrenceKey">
    | null
    | undefined = null
): boolean {
  if (!localActive || hasLocalWarning) return false;
  return findDueUpcomingMeetingForLocalRecording(dueMeetings, recorderState) !== null;
}

export function useUpcomingMeetings({
  enabled = true,
  workspaceId,
}: {
  enabled?: boolean | undefined;
  workspaceId?: string | undefined;
} = {}) {
  const call = useCall();
  const activeWorkspace = useActiveWorkspace();
  const prefer = useWorkspacePreference();
  const workspace = activeWorkspace?.lost ? null : (activeWorkspace?.workspace ?? null);
  const targetPrefer = workspaceId ?? prefer;
  const eligible =
    enabled &&
    Boolean(workspaceId || workspace) &&
    (workspaceId
      ? workspace?.id !== workspaceId ||
        (workspace.kind !== "guest" && workspace.status === undefined)
      : workspace?.kind !== "guest" && workspace?.status === undefined);

  const { value, loading } = useTopic(
    eligible && targetPrefer !== undefined
      ? { topic: "upcomingMeetings", prefer: targetPrefer }
      : null
  );

  const matchesWorkspace = !workspaceId || value?.workspace === workspaceId;
  const meetings =
    matchesWorkspace && value?.meetings ? value.meetings : EMPTY_MEETINGS;
  const dismissedKeys =
    matchesWorkspace && value?.dismissedKeys ? value.dismissedKeys : EMPTY_DISMISSED;
  const [nowMs, setNowMs] = useState(() => uiClock.now());

  useEffect(() => {
    if (!eligible || meetings.length === 0) return;
    setNowMs(uiClock.now());
    return uiClock.every(COUNTDOWN_TICK_MS, () => setNowMs(uiClock.now()));
  }, [eligible, meetings.length]);

  const dueMeetings = useMemo(() => {
    if (!eligible || meetings.length === 0) return EMPTY_MEETINGS;
    const dismissed = new Set(dismissedKeys);
    return meetings.filter(
      (meeting) =>
        !dismissed.has(meeting.occurrenceKey) && isUpcomingMeetingDue(meeting, nowMs)
    );
  }, [dismissedKeys, eligible, meetings, nowMs]);

  const dismiss = useCallback(
    (occurrenceKey: string) =>
      call("upcomingMeetings.dismiss", { occurrenceKey }).then(
        () => undefined,
        () => undefined
      ),
    [call]
  );

  const refresh = useCallback(
    () =>
      call(
        "upcomingMeetings.refresh",
        targetPrefer ? { prefer: targetPrefer } : {}
      ).then(
        () => undefined,
        () => undefined
      ),
    [call, targetPrefer]
  );

  return {
    calendarConnected: matchesWorkspace ? (value?.calendarConnected ?? false) : false,
    meetings,
    dueMeetings,
    nowMs,
    loading: eligible && (loading || !value || !matchesWorkspace),
    error: matchesWorkspace ? (value?.error ?? false) : false,
    dismiss,
    refresh,
  };
}
