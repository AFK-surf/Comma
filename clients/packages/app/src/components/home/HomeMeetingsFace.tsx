import type { UpcomingMeetingItem } from "@comma/core/contract";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { CalendarIcon, PeopleGroupIcon } from "@comma/ui/components/icons";
import {
  FeishuProviderLogo,
  GoogleCalendarProviderLogo,
  GoogleMeetProviderLogo,
  MicrosoftTeamsProviderLogo,
  normalizeProviderBrandName,
  OutlookProviderLogo,
  resolveMeetingPlatformLogo,
  resolveProviderBrandLogo,
  ZoomProviderLogo,
} from "@comma/ui/components/provider-brand-logos";
import type { CSSProperties, MouseEvent, ReactNode } from "react";
import {
  formatBotStatus,
  formatJoinLabel,
} from "../meetings/UpcomingMeetingReminderCard";
import { usePersonalMeetings } from "../meetings/usePersonalMeetings";
import {
  findActiveBotForUpcomingMeeting,
  findDueUpcomingMeetingForLocalRecording,
  isUpcomingMeetingDue,
} from "../meetings/useUpcomingMeetings";
import { LinkProviderIcon } from "../links/linkPreviewCards";
import { AvatarStack } from "../people/AvatarStack";
import { useMeetingRecorder } from "../useMeetingRecorder";
import type { HomeDailyMeetingReminder } from "./HomeDeskReminders";
import {
  meetingAhead,
  meetingTone,
  meetingTrack,
  timedMeetings,
  trackHours,
  type MeetingTone,
  type MeetingTrack,
  type TimedMeeting,
} from "./meetingDay";
import { useMinute } from "./useMinute";

export interface HomeMeetingActions {
  onFocusItem?: ((itemId: string) => void) | undefined;
  onLinkContextMenu?:
    | ((
        event: MouseEvent<HTMLElement>,
        url: string,
        options?: { sourceId?: string | undefined }
      ) => void)
    | undefined;
  onOpenUrl?:
    | ((url: string, options?: { sourceId?: string | undefined }) => void)
    | undefined;
}

/** What pressing a meeting does: its card to decide on, or its room. */
export function openMeeting(
  { href, reviewItemId, sourceId }: HomeDailyMeetingReminder,
  { onFocusItem, onOpenUrl }: HomeMeetingActions
): (() => void) | undefined {
  if (reviewItemId && onFocusItem) return () => onFocusItem(reviewItemId);
  if (href && onOpenUrl)
    return () => onOpenUrl(href, sourceId ? { sourceId } : undefined);
  return undefined;
}

/** What goes on in a meeting that is due: Comma's bot in it, or this device recording it. */
function MeetingStatus({ occurrence }: { occurrence: UpcomingMeetingItem }) {
  const messages = useCommaMessages();
  const { meetings, supported } = usePersonalMeetings();
  const { state } = useMeetingRecorder();
  const bot = supported ? findActiveBotForUpcomingMeeting(occurrence, meetings) : null;
  const recorded =
    (state.phase === "recording" || state.phase === "paused") &&
    findDueUpcomingMeetingForLocalRecording([occurrence], state) !== null;
  if (!bot && !recorded) return null;
  return (
    <span className="comma-meeting-live" data-testid="fp-daily-meeting-status">
      {bot
        ? formatBotStatus(bot.status, messages)
        : messages.ui_meeting_recorder_recording()}
    </span>
  );
}

const linkMenu = (
  { href, sourceId }: HomeDailyMeetingReminder,
  { onLinkContextMenu }: HomeMeetingActions
) =>
  href && onLinkContextMenu
    ? (event: MouseEvent<HTMLElement>) => {
        // The link's own menu, not the card's.
        event.stopPropagation();
        onLinkContextMenu(event, href, sourceId ? { sourceId } : undefined);
      }
    : undefined;

function MeetingIcon({
  meeting: { occurrence, source },
}: {
  meeting: HomeDailyMeetingReminder;
}) {
  const platform = occurrence?.meetingPlatform;
  const Logo = occurrence
    ? resolveMeetingPlatformLogo(
        platform
          ? platform === "lark"
            ? "feishu"
            : platform
          : occurrence.sourceToolkit
      )
    : undefined;
  return (
    <span aria-hidden className="comma-meeting-icon">
      {Logo ? (
        <Logo />
      ) : source ? (
        <LinkProviderIcon source={source} />
      ) : (
        <CalendarIcon />
      )}
    </span>
  );
}

export const CALENDAR_FLIP_LOGOS = [
  { id: "google-calendar", Logo: GoogleCalendarProviderLogo },
  { id: "outlook", Logo: OutlookProviderLogo },
  { id: "google-meet", Logo: GoogleMeetProviderLogo },
  { id: "zoom", Logo: ZoomProviderLogo },
  { id: "microsoft-teams", Logo: MicrosoftTeamsProviderLogo },
  { id: "feishu", Logo: FeishuProviderLogo },
] as const;

/** 3D-flipping calendar & meeting app logo tile (pure CSS GPU transform, respects prefers-reduced-motion). */
export function CalendarFlipTile({ size }: { size: "small" | "medium" | "large" }) {
  return (
    <span aria-hidden className="comma-calendar-flip-stage" data-size={size}>
      <span className="comma-calendar-flip-tile">
        {CALENDAR_FLIP_LOGOS.map(({ id, Logo }, index) => (
          <span
            className="comma-calendar-flip-logo"
            data-flip-logo={id}
            key={id}
            style={{ "--flip-index": index } as CSSProperties}
          >
            <Logo />
          </span>
        ))}
      </span>
    </span>
  );
}

/**
 * Unconnected Meetings card face (1x1 regular & 2x1 large): rendered inside a single
 * whole-card clickable trigger (no nested buttons).
 */
export function MeetingsConnectCardFace({
  headerIcon,
  size,
}: {
  headerIcon?: ReactNode;
  size: "small" | "medium" | "large";
}) {
  const messages = useCommaMessages();
  return (
    <>
      {size !== "small" ? (
        <span className="comma-widget-head comma-meetings-connect-head">
          <span aria-hidden className="comma-widget-icon">
            {headerIcon ?? <CalendarIcon />}
          </span>
          <span className="comma-widget-title">{messages.home_daily_meetings()}</span>
        </span>
      ) : null}
      <span className="comma-meetings-connect-well" data-size={size}>
        <CalendarFlipTile size={size} />
        <span className="comma-meetings-connect-copy">
          {messages.home_daily_meetings_connect()}
        </span>
        <span aria-hidden className="comma-meetings-connect-cta">
          {messages.settings_providers_connect()}
        </span>
      </span>
    </>
  );
}

/** The calendar the meetings are read from. */
export function CalendarLogo({ app }: { app: string | undefined }) {
  const name = normalizeProviderBrandName(app);
  const Logo = resolveProviderBrandLogo(
    name === "microsoftoutlook"
      ? "outlook"
      : name === "calendar"
        ? "googlecalendar"
        : name
  );
  return Logo ? <Logo /> : <CalendarIcon />;
}

/** Who else is in it; how many, where the calendar does not say who. */
function MeetingFaces({
  max,
  meeting: { faces = [], occurrence },
  size,
}: {
  max: number;
  meeting: HomeDailyMeetingReminder;
  size: "2xs" | "compact";
}) {
  const messages = useCommaMessages();
  const count = Math.max(occurrence?.attendeeCount ?? 0, faces.length);
  if (count === 0) return null;
  return (
    <span className="comma-meeting-faces">
      <span aria-hidden>
        {faces.length > 0 ? (
          <AvatarStack
            max={max}
            people={faces}
            size={size}
            surface="row"
            total={count}
          />
        ) : (
          <>
            <PeopleGroupIcon />
            {count}
          </>
        )}
      </span>
      <span className="sr-only">
        {count === 1
          ? messages.upcoming_meeting_one_person_invited()
          : messages.upcoming_meeting_people_invited({ count: String(count) })}
      </span>
    </span>
  );
}

/** How soon: minutes within the hour, the time before that, and that it goes on. */
function Countdown({ ahead, now }: { ahead: TimedMeeting; now: number }) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const startOf = useStart();
  const { state, time } = ahead;
  const minuteOfDay = (now - new Date(now).setHours(0, 0, 0, 0)) / 60_000;
  const minutes = time ? Math.ceil(time.start - minuteOfDay) : Number.POSITIVE_INFINITY;
  if (state !== "live" && minutes <= 60)
    return (
      <span className="comma-meeting-when">
        {new Intl.NumberFormat(locale, {
          style: "unit",
          unit: "minute",
          unitDisplay: "short",
        })
          .formatToParts(Math.max(1, minutes))
          .map(({ type, value }) =>
            type === "unit" ? <small key={type}>{value}</small> : value.trim()
          )}
      </span>
    );
  return (
    <span className="comma-meeting-when" data-word={state === "live" ? "" : undefined}>
      {state === "live" ? <i aria-hidden /> : null}
      {state === "live" ? messages.upcoming_meeting_now() : startOf(ahead)}
    </span>
  );
}

/** When it begins, as the reader's own clock writes it. */
function useStart() {
  const locale = useCommaLocale();
  return ({ meeting: { timeLabel }, time }: TimedMeeting) =>
    time
      ? new Intl.DateTimeFormat(locale, {
          hour: "numeric",
          minute: "2-digit",
          timeZone: "UTC",
        }).format(time.start * 60_000)
      : timeLabel;
}

/** From when to when, as the reader's own clock writes it. */
function useSpan() {
  const locale = useCommaLocale();
  return ({ meeting: { occurrence, timeLabel } }: TimedMeeting) =>
    occurrence
      ? new Intl.DateTimeFormat(locale, {
          hour: "numeric",
          minute: "2-digit",
        }).formatRange(Date.parse(occurrence.startAt), Date.parse(occurrence.endAt))
      : timeLabel;
}

const share = (value: number) => `${(value * 100).toFixed(3)}%`;

function Track({
  hours,
  tone,
  track,
}: {
  hours?: boolean;
  tone: MeetingTone | undefined;
  track: MeetingTrack;
}) {
  const locale = useCommaLocale();
  const clock = new Intl.DateTimeFormat(locale, { hour: "numeric", timeZone: "UTC" });
  return (
    <div
      aria-hidden
      className="comma-meeting-track"
      data-hours={hours || undefined}
      data-tone={tone}
    >
      <div className="comma-meeting-line">
        {track.stretches.map(({ end, id, start, state }) => (
          <i
            data-state={state}
            key={id}
            style={
              {
                insetInlineStart: share(start),
                width: `max(4px, calc(${share(end - start)} - 1px))`,
              } satisfies CSSProperties
            }
          />
        ))}
        {track.now === undefined ? null : (
          <b style={{ insetInlineStart: share(track.now) }} />
        )}
      </div>
      {hours ? (
        <div className="comma-meeting-hours">
          {trackHours(track).map((hour) => (
            <span
              key={hour}
              style={{
                insetInlineStart: share(
                  (hour * 60 - track.from) / (track.to - track.from)
                ),
              }}
            >
              {clock.format(hour * 3_600_000)}
            </span>
          ))}
        </div>
      ) : null}
    </div>
  );
}

function JoinButton({
  actions: { onOpenUrl },
  meeting: { occurrence, sourceId },
  wide,
}: {
  actions: HomeMeetingActions;
  meeting: HomeDailyMeetingReminder;
  /** All of the card's foot, with the name of the room in it. */
  wide?: boolean;
}) {
  const messages = useCommaMessages();
  const url = occurrence?.meetingUrl;
  if (!url || !onOpenUrl) return null;
  const label = formatJoinLabel(occurrence, messages);
  return (
    <button
      className="comma-meeting-join"
      data-testid="fp-daily-meeting-join"
      data-wide={wide || undefined}
      onClick={() => onOpenUrl(url, sourceId ? { sourceId } : undefined)}
      title={label}
      type="button"
    >
      {wide ? label : messages.home_widget_join()}
    </button>
  );
}

const canJoin = (
  { occurrence }: HomeDailyMeetingReminder,
  { onOpenUrl }: HomeMeetingActions,
  now: number
) =>
  Boolean(occurrence?.meetingUrl && onOpenUrl && isUpcomingMeetingDue(occurrence, now));

interface MeetingsFace {
  actions: HomeMeetingActions;
  meetings: readonly HomeDailyMeetingReminder[];
}

interface StaticMeetingsFace extends MeetingsFace {
  compact?: boolean | undefined;
  now: number;
  staticPreview?: boolean | undefined;
}

/** Pure render body of the Regular Meetings card; shared by live Home and static chat thumbnails. */
export function NextMeetingFace({
  actions,
  meetings,
  now,
  staticPreview = false,
}: StaticMeetingsFace) {
  const messages = useCommaMessages();
  const day = timedMeetings(meetings, now);
  const ahead = meetingAhead(day);
  const open =
    !staticPreview && ahead ? openMeeting(ahead.meeting, actions) : undefined;
  return (
    <div className="comma-meeting-next" data-tone={ahead && meetingTone(ahead, now)}>
      {ahead ? (
        staticPreview ? (
          <div className="comma-meeting-lead" data-testid="fp-daily-meeting-next">
            <span className="comma-meeting-top">
              <Countdown ahead={ahead} now={now} />
              <MeetingIcon meeting={ahead.meeting} />
            </span>
            <span className="comma-meeting-title">{ahead.meeting.title}</span>
            <span className="comma-meeting-about">
              <MeetingFaces max={4} meeting={ahead.meeting} size="compact" />
            </span>
          </div>
        ) : (
          <button
            className="comma-meeting-lead"
            data-testid="fp-daily-meeting-next"
            disabled={!open}
            onClick={open}
            onContextMenu={linkMenu(ahead.meeting, actions)}
            type="button"
          >
            <span className="comma-meeting-top">
              <Countdown ahead={ahead} now={now} />
              <MeetingIcon meeting={ahead.meeting} />
            </span>
            <span className="comma-meeting-title">{ahead.meeting.title}</span>
            <span className="comma-meeting-about">
              <MeetingFaces max={4} meeting={ahead.meeting} size="compact" />
              {ahead.meeting.occurrence ? (
                <MeetingStatus occurrence={ahead.meeting.occurrence} />
              ) : null}
            </span>
          </button>
        )
      ) : (
        <p className="comma-widget-text">{messages.home_widget_no_meetings()}</p>
      )}
      <div className="comma-widget-well">
        {!staticPreview && ahead && canJoin(ahead.meeting, actions, now) ? (
          <JoinButton actions={actions} meeting={ahead.meeting} wide />
        ) : (
          <Track
            tone={ahead && meetingTone(ahead, now)}
            track={meetingTrack(day, now)}
          />
        )}
      </div>
    </div>
  );
}

/** The next one: how soon, what, and the day it is in; the way in once it is due. */
export function NextMeeting({ actions, meetings }: MeetingsFace) {
  const now = useMinute();
  return <NextMeetingFace actions={actions} meetings={meetings} now={now} />;
}

/** Rows under the track; the one ahead stands over it. */
const restShown = 5;

/** Pure render body of the Large Meetings card; shared by live Home and static chat thumbnails. */
export function MeetingDayFace({
  actions,
  compact = false,
  meetings,
  now,
  staticPreview = false,
}: StaticMeetingsFace) {
  const messages = useCommaMessages();
  const spanOf = useSpan();
  const startOf = useStart();
  const day = timedMeetings(meetings, now);
  const ahead = meetingAhead(day);
  const others = day.filter((one) => one !== ahead);
  // What is over makes way first where they do not all fit.
  const over = others.filter(({ state }) => state === "over").length;
  const from = Math.max(0, Math.min(over, others.length - restShown));
  const open =
    !staticPreview && ahead ? openMeeting(ahead.meeting, actions) : undefined;
  const span = ahead && spanOf(ahead);
  return (
    <div className="comma-meeting-day">
      {ahead ? (
        <div className="comma-meeting-ahead" data-tone={meetingTone(ahead, now)}>
          {staticPreview ? (
            <div className="comma-meeting-lead" data-testid="fp-daily-meeting-next">
              <span className="comma-meeting-top">
                <Countdown ahead={ahead} now={now} />
                <MeetingFaces max={4} meeting={ahead.meeting} size="compact" />
              </span>
              <span className="comma-meeting-about">
                <MeetingIcon meeting={ahead.meeting} />
                <span className="comma-meeting-title">{ahead.meeting.title}</span>
                {span ? <time>{span}</time> : null}
                {!ahead.meeting.occurrence && ahead.meeting.meta ? (
                  <span>{ahead.meeting.meta}</span>
                ) : null}
              </span>
            </div>
          ) : (
            <button
              className="comma-meeting-lead"
              data-testid="fp-daily-meeting-next"
              disabled={!open}
              onClick={open}
              onContextMenu={linkMenu(ahead.meeting, actions)}
              type="button"
            >
              <span className="comma-meeting-top">
                <Countdown ahead={ahead} now={now} />
                <MeetingFaces max={4} meeting={ahead.meeting} size="compact" />
              </span>
              <span className="comma-meeting-about">
                <MeetingIcon meeting={ahead.meeting} />
                <span className="comma-meeting-title">{ahead.meeting.title}</span>
                {ahead.meeting.occurrence ? (
                  <MeetingStatus occurrence={ahead.meeting.occurrence} />
                ) : null}
                {span ? <time>{span}</time> : null}
                {!ahead.meeting.occurrence && ahead.meeting.meta ? (
                  <span>{ahead.meeting.meta}</span>
                ) : null}
              </span>
            </button>
          )}
          {!staticPreview && canJoin(ahead.meeting, actions, now) ? (
            <JoinButton actions={actions} meeting={ahead.meeting} />
          ) : null}
        </div>
      ) : (
        <p className="comma-widget-text">{messages.home_widget_no_meetings()}</p>
      )}
      <div className="comma-widget-well">
        <Track
          hours={!compact}
          tone={ahead && meetingTone(ahead, now)}
          track={meetingTrack(day, now)}
        />
      </div>
      {!compact && others.length > 0 ? (
        <ul className="comma-meeting-rest">
          {others.slice(from, from + restShown).map((one) => {
            const { meeting, state } = one;
            const openThis = staticPreview ? undefined : openMeeting(meeting, actions);
            const start = startOf(one);
            return (
              <li key={meeting.id}>
                {staticPreview ? (
                  <div
                    className="comma-meeting-row"
                    data-state={state}
                    data-testid="fp-daily-meeting-row"
                  >
                    <MeetingIcon meeting={meeting} />
                    <span className="comma-meeting-title">{meeting.title}</span>
                    {state === "over" ? null : (
                      <MeetingFaces max={3} meeting={meeting} size="2xs" />
                    )}
                    {start ? <time>{start}</time> : null}
                  </div>
                ) : (
                  <button
                    className="comma-meeting-row"
                    data-state={state}
                    data-testid="fp-daily-meeting-row"
                    disabled={!openThis}
                    onClick={openThis}
                    onContextMenu={linkMenu(meeting, actions)}
                    type="button"
                  >
                    <MeetingIcon meeting={meeting} />
                    <span className="comma-meeting-title">{meeting.title}</span>
                    {state === "over" ? null : (
                      <MeetingFaces max={3} meeting={meeting} size="2xs" />
                    )}
                    {start ? <time>{start}</time> : null}
                  </button>
                )}
                {!staticPreview && canJoin(meeting, actions, now) ? (
                  <JoinButton actions={actions} meeting={meeting} />
                ) : null}
              </li>
            );
          })}
        </ul>
      ) : null}
    </div>
  );
}

/** The day: the one ahead, the track of all of them, and the others by name. */
export function MeetingDay({
  actions,
  compact = false,
  meetings,
}: MeetingsFace & { compact?: boolean | undefined }) {
  const now = useMinute();
  return (
    <MeetingDayFace actions={actions} compact={compact} meetings={meetings} now={now} />
  );
}
