import type { TaskRequestContact } from "@comma/core/contract";
import { describe, expect, it } from "vitest";
import type { HomeDailyMeetingReminder } from "../HomeDeskReminders";
import { meetingAhead, meetingTone, timedMeetings } from "../meetingDay";
import { meetingFaces, mergeHomePeople } from "../meetingFaces";

const minute = 60_000;
const nine = new Date(2026, 11, 8, 9).getTime();

const from = (id: string, startsIn: number, lasts = 30): HomeDailyMeetingReminder => ({
  id,
  title: id,
  sortMinutes: 9 * 60 + startsIn,
  occurrence: {
    id,
    occurrenceKey: id,
    title: id,
    startAt: new Date(nine + startsIn * minute).toISOString(),
    endAt: new Date(nine + (startsIn + lasts) * minute).toISOString(),
    attendeeCount: 2,
    meetingUrl: null,
    meetingPlatform: null,
    meetCode: null,
    htmlLink: null,
    sourceToolkit: "googlecalendar",
    organizerSelf: false,
    botEligible: false,
  },
});

describe("the meeting ahead", () => {
  it.each([
    ["goes on", -10, "live"],
    ["begins this minute", 0, "live"],
    ["begins within five minutes", 5, "soon"],
    ["is further off", 6, "next"],
  ] as const)("says how pressing one that %s is", (_, startsIn, tone) => {
    const ahead = meetingAhead(timedMeetings([from("review", startsIn)], nine))!;
    expect(meetingTone(ahead, nine)).toBe(tone);
  });

  it("is the one that goes on, before the one that comes", () => {
    const day = timedMeetings(
      [from("over", -60), from("on", -5), from("to come", 3)],
      nine
    );
    expect(meetingAhead(day)?.meeting.id).toBe("on");
  });
});

const maya: TaskRequestContact = {
  avatar: { source: "group-file", group: "group", path: "maya.png" },
  email: "maya@example.com",
  id: "u-maya",
  lastAt: null,
  lastTitle: null,
  name: "Maya Chen",
  receives: [],
  sends: null,
  waiting: null,
};

describe("the faces of a meeting", () => {
  it("shows a teammate's own picture and name, and an outsider's initials", () => {
    const faces = meetingFaces(
      {
        attendees: [
          { name: "maya", email: "Maya@example.com" },
          { name: "Priya Rao", email: "priya@example.com" },
        ],
      },
      [maya]
    );
    expect(faces).toMatchObject([
      { name: "Maya Chen", avatar: maya.avatar },
      { name: "Priya Rao", avatar: null },
    ]);
  });

  it("keeps an outsider's colour from one meeting to the next", () => {
    const priya = { name: "Priya Rao", email: "priya@example.com" };
    const alone = meetingFaces({ attendees: [priya] }, undefined);
    const beside = meetingFaces(
      { attendees: [{ name: "Sam Ortiz" }, priya] },
      undefined
    );
    expect(beside[1]!.tint).toBe(alone[0]!.tint);
  });

  it("shows none for a server that names nobody", () => {
    expect(meetingFaces({}, [maya])).toEqual([]);
    expect(meetingFaces({ attendees: [{}] }, [maya])).toEqual([]);
  });

  it("merges org colleagues and signed-in user so meeting attendees resolve avatars on first load", () => {
    const merged = mergeHomePeople(
      [
        {
          ...maya,
          avatar: null,
        },
      ],
      [
        {
          bftUserId: "bft-maya",
          commaUserId: "u-maya",
          workspaceId: "ws-maya",
          name: "Maya Chen",
          email: "maya@example.com",
          avatar: {
            source: "colleague-avatar",
            workspace: "ws-team",
            colleague: "ws-maya",
            revision: "rev-maya",
          },
          connected: true,
        },
        {
          bftUserId: "bft-dan",
          commaUserId: "u-dan",
          workspaceId: "ws-dan",
          name: "Dan Li",
          email: "dan@example.com",
          avatar: {
            source: "colleague-avatar",
            workspace: "ws-team",
            colleague: "ws-dan",
            revision: "rev-dan",
          },
          connected: true,
        },
      ],
      {
        id: "u-self",
        name: "Lin Self",
        email: "lin@example.com",
        avatarRevision: "rev-self",
      }
    );

    const faces = meetingFaces(
      {
        attendees: [
          { name: "maya", email: "Maya@example.com" },
          { name: "Dan", email: "dan@example.com" },
          { name: "Lin", email: "lin@example.com" },
        ],
      },
      merged
    );
    expect(faces).toMatchObject([
      {
        name: "Maya Chen",
        avatar: {
          source: "colleague-avatar",
          workspace: "ws-team",
          colleague: "ws-maya",
          revision: "rev-maya",
        },
      },
      {
        name: "Dan Li",
        avatar: {
          source: "colleague-avatar",
          workspace: "ws-team",
          colleague: "ws-dan",
          revision: "rev-dan",
        },
      },
      {
        name: "Lin Self",
        avatar: { source: "avatar", revision: "rev-self" },
      },
    ]);
  });
});
