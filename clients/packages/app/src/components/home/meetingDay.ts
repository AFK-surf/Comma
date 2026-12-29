import type { HomeDailyMeetingReminder } from "./HomeDeskReminders";

/**
 * The day's meetings as one track: the day from its first hour to its last,
 * each meeting a stretch of it, and now a needle on it.
 */

const dayMinutes = 24 * 60;
/** One only read in a briefing says no end: an hour. */
const usualLength = 60;
const usualDay = { from: 9 * 60, to: 18 * 60 };

export type MeetingState = "over" | "live" | "next" | "later";

export interface TimedMeeting {
  readonly meeting: HomeDailyMeetingReminder;
  readonly state: MeetingState;
  /** Minutes of the day; absent for one without a time, or a whole day long. */
  readonly time?: { readonly start: number; readonly end: number } | undefined;
}

export interface MeetingTrack {
  /** Minutes of the day, on whole hours. */
  readonly from: number;
  readonly to: number;
  /** Shares of the track, 0 to 1. */
  readonly stretches: readonly {
    readonly id: string;
    readonly start: number;
    readonly end: number;
    readonly state: MeetingState;
  }[];
  readonly now: number | undefined;
}

const startOfDay = (now: number) => new Date(now).setHours(0, 0, 0, 0);

function timeOf(
  { occurrence, sortMinutes }: HomeDailyMeetingReminder,
  day: number
): TimedMeeting["time"] {
  if (!occurrence)
    return sortMinutes < dayMinutes
      ? { start: sortMinutes, end: Math.min(dayMinutes, sortMinutes + usualLength) }
      : undefined;
  const from = (Date.parse(occurrence.startAt) - day) / 60_000;
  const to = (Date.parse(occurrence.endAt) - day) / 60_000;
  if (Number.isNaN(from + to) || to - from >= dayMinutes) return undefined;
  // One over midnight is on the track for as much of it as is today.
  const start = Math.max(0, Math.min(dayMinutes, from));
  return { start, end: Math.max(start, Math.min(dayMinutes, to)) };
}

/** Where each meeting stands at `now`; the first one not begun is the next. */
export function timedMeetings(
  meetings: readonly HomeDailyMeetingReminder[],
  now: number
): TimedMeeting[] {
  const day = startOfDay(now);
  const at = (now - day) / 60_000;
  let next = false;
  return meetings.map((meeting) => {
    const time = timeOf(meeting, day);
    if (!time) return { meeting, state: "later" };
    if (time.end <= at) return { meeting, time, state: "over" };
    if (time.start <= at) return { meeting, time, state: "live" };
    const state = next ? "later" : "next";
    next = true;
    return { meeting, time, state };
  });
}

/** How pressing the one ahead is: it goes on, it begins within five minutes, or it is the next. */
export type MeetingTone = "live" | "soon" | "next";
const soon = 5;

export function meetingTone({ state, time }: TimedMeeting, now: number): MeetingTone {
  if (state === "live") return "live";
  const minutes = time ? time.start - (now - startOfDay(now)) / 60_000 : undefined;
  return minutes !== undefined && minutes <= soon ? "soon" : "next";
}

/** The one to show now: what goes on, else what comes. */
export const meetingAhead = (day: readonly TimedMeeting[]) =>
  day.find(({ state }) => state === "live") ??
  day.find(({ state }) => state === "next") ??
  day.find(({ state }) => state === "later");

export function meetingTrack(day: readonly TimedMeeting[], now: number): MeetingTrack {
  const timed = day.flatMap(({ meeting, state, time }) =>
    time ? [{ id: meeting.id, state, ...time }] : []
  );
  const from = Math.min(
    usualDay.from,
    ...timed.map(({ start }) => Math.floor(start / 60) * 60)
  );
  const to = Math.max(usualDay.to, ...timed.map(({ end }) => Math.ceil(end / 60) * 60));
  const share = (minute: number) => (minute - from) / (to - from);
  const at = (now - startOfDay(now)) / 60_000;
  return {
    from,
    to,
    stretches: timed.map(({ end, id, start, state }) => ({
      id,
      state,
      start: share(start),
      end: share(end),
    })),
    now: at >= from && at <= to ? share(at) : undefined,
  };
}

/** The hours written under a track: three to five of them, evenly apart. */
export function trackHours({ from, to }: MeetingTrack): number[] {
  const hours = (to - from) / 60;
  const step = [1, 2, 3, 4, 6].find((every) => hours / every <= 4) ?? 6;
  const first = Math.ceil(from / 60 / step) * step;
  const out: number[] = [];
  for (let hour = first; hour * 60 <= to; hour += step) out.push(hour);
  return out;
}
