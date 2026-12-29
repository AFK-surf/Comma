import {
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type KeyboardEvent,
  type ReactNode,
} from "react";
import type { PersonalMeetingItem, UpcomingMeetingItem } from "@comma/core/contract";
import { useCommaMessages } from "@comma/i18n/react";
import { uiClock } from "@comma/ui/clock";
import { AiInputVoiceWaveform } from "@comma/ui/components/ai-input/voice/AiInputVoiceWaveform";
import { Button } from "@comma/ui/components/Button";
import {
  ArrowUpRightIcon,
  CalendarIcon,
  ChevronRightSmallIcon,
  LoadingCircleIcon,
  MicrophoneIcon,
  PauseIcon,
  PlayIcon,
  StopIcon,
  VideoIcon,
  XIcon,
} from "@comma/ui/components/icons";
import { CommaMark } from "@comma/ui/components/login/BrandMarks";
import {
  formatMeetingRecorderDuration,
  meetingWaveformLevel,
} from "@comma/ui/components/meeting-recorder";
import {
  GoogleMeetAppTileLogo,
  MicrosoftTeamsAppTileLogo,
  resolveMeetingPlatformLogo,
  ZoomAppTileLogo,
} from "@comma/ui/components/provider-brand-logos";
import { cx } from "@comma/ui/components/utils";

const SOON_THRESHOLD_MS = 5 * 60_000;

export interface UpcomingMeetingLocalRecording {
  phase: "recording" | "paused";
  level: number;
  durationMs: number;
  onPause: () => void;
  onResume: () => void;
  onStop: () => void;
}

export interface UpcomingMeetingReminderCardProps {
  meetings: readonly UpcomingMeetingItem[];
  nowMs: number;
  botSupported?: boolean;
  activeBotForMeeting?: (meeting: UpcomingMeetingItem) => PersonalMeetingItem | null;
  localRecording?: UpcomingMeetingLocalRecording | null;
  localRecordingForMeeting?: (
    meeting: UpcomingMeetingItem
  ) => UpcomingMeetingLocalRecording | null;
  canRecordLocally?: boolean;
  onJoinMeeting: (meeting: UpcomingMeetingItem) => void;
  onDismiss: (meeting: UpcomingMeetingItem) => void;
  onSendBot?: (meeting: UpcomingMeetingItem) => Promise<unknown>;
  onLeaveBot?: (meetingId: string) => Promise<unknown>;
  onViewBotTask?: (bot: PersonalMeetingItem) => void;
  onStartLocalRecording?: (meeting: UpcomingMeetingItem) => void;
}

export function formatCountdown(
  startAt: string,
  nowMs: number,
  m: ReturnType<typeof useCommaMessages>
): string {
  const startMs = Date.parse(startAt);
  if (Number.isNaN(startMs)) return m.upcoming_meeting_now();
  const diffMs = startMs - nowMs;
  if (diffMs > 0) {
    if (diffMs < 60_000) return m.upcoming_meeting_in_less_than_min();
    const totalMinutes = Math.ceil(diffMs / 60_000);
    if (totalMinutes >= 60) {
      const hours = Math.floor(totalMinutes / 60);
      const minutes = totalMinutes % 60;
      return m.upcoming_meeting_in_hours_minutes({
        hours: String(hours),
        minutes: String(minutes),
      });
    }
    return m.upcoming_meeting_in_minutes({ minutes: String(totalMinutes) });
  }
  const startedMinutes = Math.floor(-diffMs / 60_000);
  if (startedMinutes < 1) return m.upcoming_meeting_now();
  return m.upcoming_meeting_started_minutes_ago({
    minutes: String(startedMinutes),
  });
}

function meetingUrgency(startAt: string, nowMs: number): "live" | "soon" | null {
  const startMs = Date.parse(startAt);
  if (Number.isNaN(startMs)) return "live";
  const diffMs = startMs - nowMs;
  if (diffMs <= 0) return "live";
  if (diffMs <= SOON_THRESHOLD_MS) return "soon";
  return null;
}

export function formatJoinLabel(
  meeting: UpcomingMeetingItem,
  m: ReturnType<typeof useCommaMessages>
): string {
  if (!meeting.meetingUrl) return m.upcoming_meeting_open_calendar();
  switch (meeting.meetingPlatform) {
    case "google_meet":
      return m.upcoming_meeting_join_google_meet();
    case "zoom":
      return m.upcoming_meeting_join_zoom();
    case "teams":
      return m.upcoming_meeting_join_teams();
    case "lark":
      return m.upcoming_meeting_join_lark();
    default:
      return m.upcoming_meeting_join_generic();
  }
}

export function formatBotStatus(
  status: string,
  m: ReturnType<typeof useCommaMessages>
): string {
  switch (status) {
    case "waiting_room":
      return m.personal_meeting_bot_status_waiting_room();
    case "in_meeting":
      return m.personal_meeting_bot_status_in_meeting();
    case "leaving":
      return m.personal_meeting_bot_status_leaving();
    default:
      return m.personal_meeting_bot_status_joining();
  }
}

function botStatusTone(status: string): "joining" | "soon" | "live" | "muted" {
  switch (status) {
    case "in_meeting":
      return "live";
    case "waiting_room":
      return "soon";
    case "leaving":
      return "muted";
    default:
      return "joining";
  }
}

function MeetingPlatformTile({
  meeting,
  size = "md",
  badgeTone = null,
  badgePulses = false,
}: {
  meeting: UpcomingMeetingItem;
  size?: "md" | "sm";
  badgeTone?: "live" | "soon" | "joining" | "muted" | null;
  badgePulses?: boolean;
}) {
  const sizeAttr = size === "sm" ? { "data-size": "sm" as const } : {};
  const fallbackIconClass = size === "sm" ? "size-3" : "size-4";

  let artwork: ReactNode;
  let isFallback = false;

  if (meeting.meetingUrl) {
    if (meeting.meetingPlatform === "google_meet") {
      artwork = (
        <GoogleMeetAppTileLogo className="comma-upcoming-meeting-tile-artwork" />
      );
    } else if (meeting.meetingPlatform === "zoom") {
      artwork = <ZoomAppTileLogo className="comma-upcoming-meeting-tile-artwork" />;
    } else if (meeting.meetingPlatform === "teams") {
      artwork = (
        <MicrosoftTeamsAppTileLogo className="comma-upcoming-meeting-tile-artwork" />
      );
    } else if (meeting.meetingPlatform === "lark") {
      const FeishuTile = resolveMeetingPlatformLogo("feishu");
      if (FeishuTile) {
        artwork = <FeishuTile className="comma-upcoming-meeting-tile-artwork" />;
      } else {
        isFallback = true;
        artwork = <VideoIcon className={fallbackIconClass} />;
      }
    } else {
      isFallback = true;
      artwork = <VideoIcon className={fallbackIconClass} />;
    }
  } else {
    const CalendarTile = resolveMeetingPlatformLogo(meeting.sourceToolkit);
    if (CalendarTile) {
      artwork = <CalendarTile className="comma-upcoming-meeting-tile-artwork" />;
    } else {
      isFallback = true;
      artwork = <CalendarIcon className={fallbackIconClass} />;
    }
  }

  return (
    <span
      className={cx(
        "comma-upcoming-meeting-tile",
        isFallback && "comma-upcoming-meeting-tile-fallback"
      )}
      aria-hidden="true"
      {...sizeAttr}
    >
      {artwork}
      {badgeTone && (
        <span className="comma-upcoming-meeting-tile-badge">
          <StatusDot tone={badgeTone} pulses={badgePulses} />
        </span>
      )}
    </span>
  );
}

function StatusDot({
  tone,
  pulses = false,
}: {
  tone: "live" | "soon" | "joining" | "muted";
  pulses?: boolean;
}) {
  return (
    <span
      className="comma-upcoming-meeting-status-dot"
      data-tone={tone}
      aria-hidden="true"
    >
      {pulses && <span className="comma-upcoming-meeting-status-dot-halo" />}
      <span className="comma-upcoming-meeting-status-dot-core" />
    </span>
  );
}

export function UpcomingMeetingReminderCard({
  meetings,
  nowMs,
  botSupported = false,
  activeBotForMeeting,
  localRecording = null,
  localRecordingForMeeting,
  canRecordLocally = false,
  onJoinMeeting,
  onDismiss,
  onSendBot,
  onLeaveBot,
  onViewBotTask,
  onStartLocalRecording,
}: UpcomingMeetingReminderCardProps) {
  const m = useCommaMessages();
  const [selectedKey, setSelectedKey] = useState<string | null>(null);
  const [deckDirection, setDeckDirection] = useState<"next" | "prev">("next");
  const [deckSwapCount, setDeckSwapCount] = useState(0);
  const [exitingCard, setExitingCard] = useState<{
    swapId: number;
    meeting: UpcomingMeetingItem;
    metaLine: string;
    direction: "next" | "prev";
    height: number | null;
  } | null>(null);
  const [sendingKey, setSendingKey] = useState<string | null>(null);
  const [leavingId, setLeavingId] = useState<string | null>(null);
  const cardInnerRef = useRef<HTMLDivElement | null>(null);
  const [cardHeight, setCardHeight] = useState<number | null>(null);
  const prevStageRef = useRef<{ occurrenceKey: string; stage: string } | null>(null);

  useEffect(() => {
    if (!exitingCard) return;
    return uiClock.after(340, () => {
      setExitingCard((current) =>
        current?.swapId === exitingCard.swapId ? null : current
      );
    });
  }, [exitingCard]);

  const foundIndex = selectedKey
    ? meetings.findIndex((item) => item.occurrenceKey === selectedKey)
    : -1;
  const safeIndex = foundIndex >= 0 ? foundIndex : 0;
  const meeting = meetings[safeIndex];
  const meetingOccurrenceKey = meeting?.occurrenceKey ?? null;

  useLayoutEffect(() => {
    const inner = cardInnerRef.current;
    if (!inner || typeof ResizeObserver === "undefined") return;
    const syncHeight = () => {
      const next = inner.offsetHeight;
      if (next > 0) {
        setCardHeight((prev) => (prev === next ? prev : next));
      }
    };
    syncHeight();
    const observer = new ResizeObserver(syncHeight);
    observer.observe(inner);
    return () => observer.disconnect();
  }, [meetingOccurrenceKey]);
  const matchedBot = meeting ? (activeBotForMeeting?.(meeting) ?? null) : null;
  const activeLocalRecording = meeting
    ? localRecordingForMeeting
      ? localRecordingForMeeting(meeting)
      : localRecording
    : null;
  const showBotControls = Boolean(
    meeting && botSupported && meeting.botEligible && meeting.meetingUrl
  );
  const isLeavingBot =
    matchedBot !== null &&
    (leavingId === matchedBot.meetingId || matchedBot.status === "leaving");
  const botStatus =
    matchedBot !== null ? (isLeavingBot ? "leaving" : matchedBot.status) : null;
  const hasActiveBot = Boolean(showBotControls && matchedBot && botStatus);
  const sessionStageKey = activeLocalRecording
    ? "local"
    : hasActiveBot
      ? "bot"
      : "idle";
  const shouldAnimateStage =
    meetingOccurrenceKey !== null &&
    prevStageRef.current !== null &&
    prevStageRef.current.occurrenceKey === meetingOccurrenceKey &&
    prevStageRef.current.stage !== sessionStageKey;

  useEffect(() => {
    if (meetingOccurrenceKey === null) {
      prevStageRef.current = null;
      return;
    }
    prevStageRef.current = {
      occurrenceKey: meetingOccurrenceKey,
      stage: sessionStageKey,
    };
  }, [meetingOccurrenceKey, sessionStageKey]);

  if (!meeting) return null;

  const hasStack = meetings.length > 1;
  const nextIndex = hasStack ? (safeIndex + 1) % meetings.length : 0;
  const nextMeeting = hasStack ? meetings[nextIndex] : null;
  const extraCount = meetings.length > 2 ? meetings.length - 2 : 0;

  const countdown = formatCountdown(meeting.startAt, nowMs, m);
  const urgency = meetingUrgency(meeting.startAt, nowMs);
  const attendeeText =
    meeting.attendeeCount > 1
      ? m.upcoming_meeting_people_invited({
          count: String(meeting.attendeeCount),
        })
      : meeting.attendeeCount === 1
        ? m.upcoming_meeting_one_person_invited()
        : null;
  const metaLine = attendeeText ? `${countdown} • ${attendeeText}` : countdown;
  const joinUrl = meeting.meetingUrl ?? meeting.htmlLink;
  const isSendingBot = sendingKey === meeting.occurrenceKey;

  const handleSendBot = async () => {
    if (!onSendBot || isSendingBot) return;
    setSendingKey(meeting.occurrenceKey);
    try {
      await onSendBot(meeting);
    } finally {
      setSendingKey((current) => (current === meeting.occurrenceKey ? null : current));
    }
  };

  const handleLeaveBot = async () => {
    if (!onLeaveBot || !matchedBot || isLeavingBot) return;
    setLeavingId(matchedBot.meetingId);
    try {
      await onLeaveBot(matchedBot.meetingId);
    } finally {
      setLeavingId((current) => (current === matchedBot.meetingId ? null : current));
    }
  };

  const showNextMeeting = () => {
    if (!hasStack) return;
    const nextSwapId = deckSwapCount + 1;
    const target = meetings[(safeIndex + 1) % meetings.length];
    if (!target) return;
    setExitingCard({
      swapId: nextSwapId,
      meeting,
      metaLine,
      direction: "next",
      height: cardHeight ?? cardInnerRef.current?.offsetHeight ?? null,
    });
    setDeckDirection("next");
    setDeckSwapCount(nextSwapId);
    setSelectedKey(target.occurrenceKey);
  };

  const showPreviousMeeting = () => {
    if (!hasStack) return;
    const nextSwapId = deckSwapCount + 1;
    const target = meetings[(safeIndex - 1 + meetings.length) % meetings.length];
    if (!target) return;
    setExitingCard({
      swapId: nextSwapId,
      meeting,
      metaLine,
      direction: "prev",
      height: cardHeight ?? cardInnerRef.current?.offsetHeight ?? null,
    });
    setDeckDirection("prev");
    setDeckSwapCount(nextSwapId);
    setSelectedKey(target.occurrenceKey);
  };

  const handlePeekKeyDown = (event: KeyboardEvent<HTMLButtonElement>) => {
    if (!hasStack) return;
    if (event.key === "ArrowRight" || event.key === "ArrowDown") {
      event.preventDefault();
      showNextMeeting();
    } else if (event.key === "ArrowLeft" || event.key === "ArrowUp") {
      event.preventDefault();
      showPreviousMeeting();
    }
  };

  const botWaiting = botStatus === "waiting_room";
  const botPulses = botStatus === "joining" || botStatus === "in_meeting";
  const canViewBotTask = Boolean(matchedBot?.conversationId && onViewBotTask);
  const hasBotActions = canViewBotTask || Boolean(onLeaveBot);

  const canSendBot = showBotControls && Boolean(onSendBot);
  const canStartLocal = Boolean(canRecordLocally && onStartLocalRecording);
  const isSplitCapture = canSendBot && canStartLocal;
  const hasActiveSession = Boolean(activeLocalRecording || hasActiveBot);
  const tileBadgeTone = activeLocalRecording
    ? activeLocalRecording.phase === "paused"
      ? "muted"
      : "live"
    : hasActiveBot && botStatus
      ? botStatusTone(botStatus)
      : null;
  const tileBadgePulses = activeLocalRecording
    ? activeLocalRecording.phase === "recording"
    : hasActiveBot && botPulses;
  const nextHasActiveBot = Boolean(
    nextMeeting &&
    botSupported &&
    nextMeeting.botEligible &&
    nextMeeting.meetingUrl &&
    activeBotForMeeting?.(nextMeeting)
  );
  const nextLocalRecording = nextMeeting
    ? (localRecordingForMeeting?.(nextMeeting) ?? null)
    : null;
  const nextSessionTone: "live" | "muted" | null = nextLocalRecording
    ? nextLocalRecording.phase === "paused"
      ? "muted"
      : "live"
    : nextHasActiveBot
      ? "live"
      : null;

  return (
    <section
      aria-label={m.upcoming_meeting_reminder_label()}
      data-slot="upcoming-meeting-reminder"
      data-testid="upcoming-meeting-reminder"
      className="comma-upcoming-meeting-deck"
    >
      <div className="comma-upcoming-meeting-stack">
        {exitingCard && (
          <div
            key={`exit-${exitingCard.swapId}`}
            aria-hidden="true"
            className="comma-upcoming-meeting-card comma-upcoming-meeting-card-exiting"
            data-deck-exit={exitingCard.direction}
            style={
              exitingCard.height !== null
                ? { height: `${exitingCard.height}px` }
                : undefined
            }
            onAnimationEnd={() =>
              setExitingCard((current) =>
                current?.swapId === exitingCard.swapId ? null : current
              )
            }
          >
            <div className="comma-upcoming-meeting-card-inner">
              <div className="comma-upcoming-meeting-card-content">
                <div className="comma-upcoming-meeting-header">
                  <MeetingPlatformTile meeting={exitingCard.meeting} />
                  <div className="comma-upcoming-meeting-copy">
                    <p className="comma-upcoming-meeting-title">
                      {exitingCard.meeting.title}
                    </p>
                    <div className="comma-upcoming-meeting-meta-row">
                      <p className="comma-upcoming-meeting-meta">
                        {exitingCard.metaLine}
                      </p>
                    </div>
                  </div>
                </div>
              </div>
            </div>
          </div>
        )}

        <div
          key={meeting.occurrenceKey}
          className="comma-upcoming-meeting-card"
          data-active={hasActiveSession ? "true" : undefined}
          data-deck-enter={deckSwapCount > 0 ? deckDirection : undefined}
          style={cardHeight !== null ? { height: `${cardHeight}px` } : undefined}
        >
          <div ref={cardInnerRef} className="comma-upcoming-meeting-card-inner">
            <div className="comma-upcoming-meeting-card-content">
              <div className="comma-upcoming-meeting-header">
                <MeetingPlatformTile
                  meeting={meeting}
                  badgeTone={tileBadgeTone}
                  badgePulses={tileBadgePulses}
                />
                <div className="comma-upcoming-meeting-copy">
                  <p
                    className="comma-upcoming-meeting-title"
                    title={meeting.title}
                    data-slot="upcoming-meeting-title"
                  >
                    {meeting.title}
                  </p>
                  <div className="comma-upcoming-meeting-meta-row">
                    {!hasActiveSession && urgency && (
                      <StatusDot tone={urgency} pulses={urgency === "live"} />
                    )}
                    <p
                      className="comma-upcoming-meeting-meta"
                      data-slot="upcoming-meeting-meta"
                    >
                      {metaLine}
                    </p>
                  </div>
                </div>
                <button
                  type="button"
                  aria-label={m.upcoming_meeting_dismiss()}
                  onClick={() => {
                    setExitingCard(null);
                    onDismiss(meeting);
                  }}
                  className="comma-upcoming-meeting-icon-btn comma-upcoming-meeting-dismiss"
                >
                  <XIcon className="size-4" />
                </button>
              </div>

              <div
                key={sessionStageKey}
                className="comma-upcoming-meeting-stage"
                data-stage={sessionStageKey}
                data-stage-enter={shouldAnimateStage ? "true" : undefined}
              >
                {activeLocalRecording ? (
                  <div
                    className="comma-upcoming-meeting-session"
                    data-slot="upcoming-meeting-local-recording"
                    data-status={activeLocalRecording.phase}
                  >
                    <div className="comma-upcoming-meeting-session-header">
                      <CommaMark
                        className="comma-upcoming-meeting-session-mark"
                        viewBox="3.75 4.44 40.56 40.56"
                      />
                      <span
                        className={cx(
                          "comma-upcoming-meeting-session-status-text",
                          activeLocalRecording.phase === "recording" &&
                            "comma-shiny-text"
                        )}
                        data-muted={
                          activeLocalRecording.phase === "paused" ? "true" : undefined
                        }
                      >
                        {activeLocalRecording.phase === "paused"
                          ? m.ui_meeting_recorder_paused()
                          : m.ui_meeting_recorder_block_recording()}
                      </span>
                      <span className="comma-upcoming-meeting-session-timer">
                        {formatMeetingRecorderDuration(activeLocalRecording.durationMs)}
                      </span>
                    </div>
                    <div
                      className="comma-upcoming-meeting-waveform"
                      aria-hidden={activeLocalRecording.phase === "paused" || undefined}
                    >
                      <AiInputVoiceWaveform
                        label={m.ui_meeting_recorder_block_recording()}
                        level={
                          activeLocalRecording.phase === "paused"
                            ? 0
                            : meetingWaveformLevel(activeLocalRecording.level)
                        }
                        paused={activeLocalRecording.phase === "paused"}
                      />
                    </div>
                    <div className="comma-upcoming-meeting-session-actions">
                      <Button
                        size="small"
                        hierarchy="secondary-gray"
                        className="comma-upcoming-meeting-session-action [&_.comma-icon-slot]:size-3.5"
                        iconLeading={
                          activeLocalRecording.phase === "paused" ? (
                            <PlayIcon />
                          ) : (
                            <PauseIcon />
                          )
                        }
                        onPress={
                          activeLocalRecording.phase === "paused"
                            ? activeLocalRecording.onResume
                            : activeLocalRecording.onPause
                        }
                      >
                        {activeLocalRecording.phase === "paused"
                          ? m.ui_meeting_recorder_block_resume()
                          : m.ui_meeting_recorder_block_pause()}
                      </Button>
                      <Button
                        size="small"
                        hierarchy="destructive"
                        className="comma-upcoming-meeting-session-action [&_.comma-icon-slot]:size-3"
                        iconLeading={<StopIcon />}
                        onPress={activeLocalRecording.onStop}
                      >
                        {m.ui_meeting_recorder_block_stop()}
                      </Button>
                    </div>
                  </div>
                ) : hasActiveBot && matchedBot && botStatus ? (
                  <div
                    className="comma-upcoming-meeting-session"
                    data-slot="upcoming-meeting-bot-status"
                    data-status={botStatus}
                  >
                    <div className="comma-upcoming-meeting-session-header">
                      <CommaMark
                        className="comma-upcoming-meeting-session-mark"
                        viewBox="3.75 4.44 40.56 40.56"
                      />
                      <span
                        className={cx(
                          "comma-upcoming-meeting-session-status-text",
                          !botWaiting && "comma-shiny-text"
                        )}
                        data-muted={botWaiting ? "true" : undefined}
                      >
                        {formatBotStatus(botStatus, m)}
                      </span>
                    </div>
                    {hasBotActions && (
                      <div
                        className="comma-upcoming-meeting-session-actions"
                        data-single={canViewBotTask && onLeaveBot ? undefined : "true"}
                      >
                        {canViewBotTask && (
                          <Button
                            size="small"
                            hierarchy="secondary-gray"
                            className="comma-upcoming-meeting-session-action [&_.comma-icon-slot]:size-3.5"
                            iconLeading={<ArrowUpRightIcon />}
                            onPress={() => onViewBotTask?.(matchedBot)}
                          >
                            {m.personal_meeting_bot_view_task()}
                          </Button>
                        )}
                        {onLeaveBot && (
                          <Button
                            size="small"
                            hierarchy="destructive"
                            className="comma-upcoming-meeting-session-action [&_.comma-icon-slot]:size-3"
                            iconLeading={<StopIcon />}
                            isDisabled={isLeavingBot}
                            isPending={isLeavingBot}
                            onPress={() => void handleLeaveBot()}
                          >
                            {m.personal_meeting_bot_leave_action()}
                          </Button>
                        )}
                      </div>
                    )}
                  </div>
                ) : null}

                {hasActiveSession ? (
                  joinUrl ? (
                    <Button
                      size="small"
                      hierarchy="secondary-gray"
                      className="comma-upcoming-meeting-join-secondary [&_.comma-icon-slot]:size-3.5"
                      iconTrailing={<ArrowUpRightIcon />}
                      onPress={() => onJoinMeeting(meeting)}
                    >
                      {formatJoinLabel(meeting, m)}
                    </Button>
                  ) : null
                ) : (
                  <div className="comma-upcoming-meeting-actions">
                    {joinUrl && (
                      <Button
                        size="medium"
                        hierarchy="primary"
                        className="comma-upcoming-meeting-join"
                        onPress={() => onJoinMeeting(meeting)}
                      >
                        {formatJoinLabel(meeting, m)}
                      </Button>
                    )}

                    {(canSendBot || canStartLocal) && (
                      <div
                        className={cx(
                          "comma-upcoming-meeting-capture-row",
                          isSplitCapture &&
                            "comma-upcoming-meeting-capture-split comma-btn-surface-secondary"
                        )}
                        data-slot="upcoming-meeting-capture-rail"
                        data-split={isSplitCapture ? "true" : undefined}
                        role={isSplitCapture ? "group" : undefined}
                      >
                        {canSendBot && (
                          <Button
                            size="small"
                            hierarchy={
                              isSplitCapture ? "tertiary-gray" : "secondary-gray"
                            }
                            className={cx(
                              "comma-upcoming-meeting-capture-primary [&_.comma-icon-slot]:size-4",
                              isSplitCapture &&
                                "comma-upcoming-meeting-capture-segment comma-upcoming-meeting-capture-segment-start"
                            )}
                            iconLeading={
                              isSendingBot ? (
                                <LoadingCircleIcon className="animate-spin text-tertiary" />
                              ) : (
                                <CommaMark
                                  className="text-primary"
                                  viewBox="3.75 4.44 40.56 40.56"
                                />
                              )
                            }
                            isDisabled={isSendingBot}
                            isPending={isSendingBot}
                            onPress={() => void handleSendBot()}
                          >
                            <span
                              className={isSendingBot ? "comma-shiny-text" : undefined}
                            >
                              {isSendingBot
                                ? m.upcoming_meeting_sending_bot()
                                : m.upcoming_meeting_send_bot()}
                            </span>
                          </Button>
                        )}
                        {isSplitCapture && (
                          <span
                            aria-hidden="true"
                            className="comma-upcoming-meeting-capture-divider"
                            data-slot="upcoming-meeting-capture-divider"
                          />
                        )}
                        {canStartLocal && onStartLocalRecording && (
                          <Button
                            size="small"
                            hierarchy={
                              isSplitCapture ? "tertiary-gray" : "secondary-gray"
                            }
                            className={
                              isSplitCapture
                                ? "comma-upcoming-meeting-capture-secondary comma-upcoming-meeting-capture-segment comma-upcoming-meeting-capture-segment-end [&_.comma-icon-slot]:size-3.5"
                                : "comma-upcoming-meeting-capture-primary [&_.comma-icon-slot]:size-3.5"
                            }
                            iconLeading={<MicrophoneIcon />}
                            isDisabled={isSendingBot}
                            aria-label={m.upcoming_meeting_record_locally()}
                            onPress={() => onStartLocalRecording(meeting)}
                          >
                            {isSplitCapture
                              ? m.upcoming_meeting_record_short()
                              : m.upcoming_meeting_record_locally()}
                          </Button>
                        )}
                      </div>
                    )}
                  </div>
                )}
              </div>
            </div>
          </div>
        </div>
      </div>

      {nextMeeting && (
        <button
          type="button"
          className="comma-upcoming-meeting-peek"
          data-slot="upcoming-meeting-stack-peek"
          aria-label={m.upcoming_meeting_stack_switch({
            title: nextMeeting.title,
          })}
          onClick={showNextMeeting}
          onKeyDown={handlePeekKeyDown}
        >
          <span
            key={nextMeeting.occurrenceKey}
            className="comma-upcoming-meeting-peek-content"
            data-deck-enter={deckSwapCount > 0 ? deckDirection : undefined}
          >
            <MeetingPlatformTile meeting={nextMeeting} size="sm" />
            <span
              className="comma-upcoming-meeting-peek-title"
              data-slot="upcoming-meeting-stack-title"
            >
              {nextMeeting.title}
            </span>
            {nextSessionTone && (
              <StatusDot tone={nextSessionTone} pulses={nextSessionTone === "live"} />
            )}
            <span className="comma-upcoming-meeting-peek-time">
              {formatCountdown(nextMeeting.startAt, nowMs, m)}
            </span>
            {extraCount > 0 && (
              <span
                className="comma-upcoming-meeting-peek-more"
                data-slot="upcoming-meeting-stack-more"
              >
                {m.upcoming_meeting_stack_more({ count: String(extraCount) })}
              </span>
            )}
            <ChevronRightSmallIcon className="comma-upcoming-meeting-peek-chevron" />
          </span>
        </button>
      )}
    </section>
  );
}
